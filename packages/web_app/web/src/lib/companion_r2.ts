/// Companions v2, Revision R2: the data behind the full companion view, the
/// sidebar's COMPANIONS section, the "Companions here" strip, "started by"
/// chips and @mentions. Pure helpers plus thin RPC wrappers that take an
/// injected `call`, so everything is unit-testable without a daemon.
///
/// Every R2.1 method is optional: a daemon that answers `unknown_method`
/// yields `null`, and callers fall back to data the web already has
/// (`chat.links.list` for crew, the snapshot's approvals for Needs you,
/// `schedule.list` for routines).

import { approvalCardText, approvalRefusal } from './approvals'
import { fileCitationName } from './citations'
import { crewStatusPill, type Companion, type CrewLink } from './companion'
import { toolRefused } from './companion_change'
import { parseChatHost, type ChatHost } from './connections'
import { extOf, mediaKind } from './file_preview'
import { unwrapResult } from './live'
import type { RpcEnvelope } from './types'

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

const UNKNOWN_METHOD = new Set(['unknown_method', 'method_not_found'])
const text = (value: unknown): string => (typeof value === 'string' ? value : '')
const num = (value: unknown): number => (typeof value === 'number' && Number.isFinite(value) ? value : 0)
const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {}
const failed = (response: RpcEnvelope) => Boolean(response.error) || response.ok === false

/// True when the daemon does not know the method (an older daemon).
export const isUnknownMethod = (response: RpcEnvelope): boolean => UNKNOWN_METHOD.has(response.error?.code ?? '')

/// Result of an optional R2 read: `unsupported` lets the UI say so instead of
/// showing an empty list as if it were real.
export type R2Read<T> = { status: 'ok'; value: T } | { status: 'unsupported' } | { status: 'error'; message: string }

async function read<T>(call: Call, method: string, params: unknown, parse: (result: unknown) => T): Promise<R2Read<T>> {
  try {
    const response = await call(method, params)
    if (isUnknownMethod(response)) return { status: 'unsupported' }
    if (failed(response)) return { status: 'error', message: response.error?.message ?? 'Request failed' }
    return { status: 'ok', value: parse(unwrapResult<unknown>(response)) }
  } catch (error) {
    return { status: 'error', message: error instanceof Error ? error.message : 'Request failed' }
  }
}

export class RpcError extends Error {
  readonly code: string

  constructor(code: string, message: string) {
    super(message)
    this.name = 'RpcError'
    this.code = code
  }
}

async function writeResult<T>(call: Call, method: string, params: unknown, fallback: string, parse: (result: unknown) => T): Promise<T> {
  const response = await call(method, params)
  if (isUnknownMethod(response)) throw new RpcError(response.error?.code ?? 'unknown_method', 'This needs a newer Verde. Update the app and try again.')
  if (failed(response)) throw new RpcError(response.error?.code ?? 'rpc_error', response.error?.message ?? fallback)
  return parse(unwrapResult<unknown>(response))
}

async function write(call: Call, method: string, params: unknown, fallback: string): Promise<void> {
  await writeResult(call, method, params, fallback, () => undefined)
}

// ---- Crew -------------------------------------------------------------------

export type CrewAttention = 'needs_you' | 'working' | 'done' | 'failed' | 'idle'

export interface CrewEntry {
  companion_id: string
  workspace_id: string
  thread_id: string
  title: string
  status: string
  attention: CrewAttention
  updated_at_ms: number
  /// When the link was made, if the daemon reports it (0 otherwise).
  created_at_ms: number
  /// Set only when the chat lives on another machine.
  host?: ChatHost | null
}

const ATTENTIONS: readonly CrewAttention[] = ['needs_you', 'working', 'done', 'failed', 'idle']

/// Attention from a chat status (chat_links / turn status words).
export function attentionOf(status: string): CrewAttention {
  switch (crewStatusPill(status).tone) {
    case 'warning': return 'needs_you'
    case 'accent': return 'working'
    case 'done': return 'done'
    case 'danger': return 'failed'
    default: return 'idle'
  }
}

/// Status dot color per attention, matching the mockup's d-amber/green/blue.
export const ATTENTION_DOT: Record<CrewAttention, string> = {
  needs_you: 'var(--warning)',
  working: 'var(--accent)',
  done: 'var(--blue, #5aa9ff)',
  failed: 'var(--danger)',
  idle: 'var(--text-subtle)',
}

export const ATTENTION_LABEL: Record<CrewAttention, string> = {
  needs_you: 'needs you',
  working: 'working',
  done: 'done',
  failed: 'failed',
  idle: 'idle',
}

export const isLive = (attention: CrewAttention) => attention === 'working' || attention === 'needs_you'

/// The daemon's `attention` words (R2 daemon API) → the UI's.
const DAEMON_ATTENTION: Record<string, CrewAttention> = {
  approval: 'needs_you', blocked: 'needs_you', failed: 'failed', running: 'working', done: 'done', idle: 'idle',
}

export function parseCrewEntries(result: unknown): CrewEntry[] {
  const rows = Array.isArray(record(result).crew) ? (record(result).crew as unknown[]) : []
  const out: CrewEntry[] = []
  for (const raw of rows) {
    const row = record(raw)
    const companion_id = text(row.companion_id)
    const workspace_id = text(row.workspace_id)
    const thread_id = text(row.thread_id)
    if (!companion_id || !workspace_id || !thread_id) continue
    const status = text(row.status) || 'idle'
    const attention = DAEMON_ATTENTION[text(row.attention)] ??
      (ATTENTIONS.includes(row.attention as CrewAttention) ? row.attention as CrewAttention : attentionOf(status))
    out.push({
      companion_id, workspace_id, thread_id, title: text(row.title) || 'Chat', status, attention,
      updated_at_ms: num(row.updated_at_ms), created_at_ms: num(row.created_at_ms),
      host: parseChatHost(row),
    })
  }
  return out
}

/// Fallback crew rows from one companion's `chat.links.list` children.
export function crewFromLinks(companion_id: string, links: readonly CrewLink[]): CrewEntry[] {
  return links.map((link) => ({
    companion_id,
    workspace_id: link.workspace_id,
    thread_id: link.local_thread_id,
    title: link.title,
    status: link.status,
    attention: attentionOf(link.status),
    updated_at_ms: link.updated_at_ms,
    created_at_ms: link.created_at_ms,
    host: link.host,
  }))
}

export const fetchCrewIndex = (call: Call) => read(call, 'companion.crew.list', {}, parseCrewEntries)

/// Distinct workspaces a companion has live crew in ("Working in N workspaces").
export function workspacesWorkingIn(crew: readonly CrewEntry[], companion_id: string): string[] {
  const ids = new Set<string>()
  for (const row of crew) if (row.companion_id === companion_id && isLive(row.attention)) ids.add(row.workspace_id)
  return [...ids]
}

/// "CREW BY WORKSPACE": one group per workspace, most urgent first inside.
/// Chats on another machine group under that machine.
export function crewByWorkspace(crew: readonly CrewEntry[]): Array<{ workspace_id: string; host?: ChatHost | null; rows: CrewEntry[] }> {
  const groups = new Map<string, CrewEntry[]>()
  for (const row of crew) {
    const key = row.host ? `host:${row.host.runtime_id || row.host.label}` : row.workspace_id
    const list = groups.get(key) ?? []
    list.push(row)
    groups.set(key, list)
  }
  const rank = (row: CrewEntry) => ATTENTIONS.indexOf(row.attention)
  return [...groups.values()].map((rows) => ({
    workspace_id: rows[0]!.workspace_id,
    host: rows[0]!.host,
    rows: rows.sort((a, b) => rank(a) - rank(b) || b.updated_at_ms - a.updated_at_ms),
  }))
}

/// The crew row for a chat, i.e. which companion started it.
export function startedBy(crew: readonly CrewEntry[], workspace_id: string, thread_id: string | null | undefined): CrewEntry | null {
  if (!thread_id) return null
  return crew.find((row) => row.workspace_id === workspace_id && row.thread_id === thread_id) ?? null
}

/// Can this companion work in that workspace?
export const inScope = (companion: Pick<Companion, 'scope' | 'scope_workspace_ids'>, workspace_id: string) =>
  companion.scope !== 'selected' || companion.scope_workspace_ids.includes(workspace_id)

/// The "Companions here" strip for one workspace.
export function companionsHere(companions: readonly Companion[], crew: readonly CrewEntry[], workspace_id: string): {
  here: Array<{ companion: Companion; chats: number; live: boolean }>
  limited: Array<{ companion: Companion; workspace_ids: string[] }>
} {
  const here: Array<{ companion: Companion; chats: number; live: boolean }> = []
  const limited: Array<{ companion: Companion; workspace_ids: string[] }> = []
  for (const companion of companions) {
    const rows = crew.filter((row) => row.companion_id === companion.id && row.workspace_id === workspace_id && !row.host)
    if (rows.length > 0) here.push({ companion, chats: rows.length, live: rows.some((row) => isLive(row.attention)) })
    else if (!inScope(companion, workspace_id)) limited.push({ companion, workspace_ids: companion.scope_workspace_ids })
  }
  return { here, limited }
}

// ---- @mentions ----------------------------------------------------------------

export interface MentionToken { start: number; end: number; query: string }

/// An `@word` being typed at the caret (start of text or after whitespace).
export function mentionAtCaret(draft: string, caret: number): MentionToken | null {
  const before = draft.slice(0, caret)
  const match = /(^|\s)@([^\s@]*)$/.exec(before)
  if (!match) return null
  const start = before.length - match[2]!.length - 1
  return { start, end: caret, query: match[2]! }
}

export interface MentionCandidate {
  companion: Companion
  note: string
  disabled: boolean
}

/// Companions offered for `@query` in a chat: started-this-chat first, then
/// in-scope ones; companions that cannot work in this workspace are greyed.
export function mentionCandidates(
  companions: readonly Companion[],
  query: string,
  context: { workspace_id: string; started_by?: string | null; labelOf?: (id: string) => string | undefined },
): MentionCandidate[] {
  const needle = query.trim().toLowerCase()
  const rows = companions
    .filter((companion) => !needle || companion.name.toLowerCase().includes(needle))
    .map((companion) => {
      const allowed = inScope(companion, context.workspace_id)
      const note = companion.id === context.started_by
        ? 'started this chat'
        : !allowed ? 'not in this workspace'
          : companion.scope === 'all' ? 'All workspaces'
            : companion.scope_workspace_ids.length === 1
              ? (context.labelOf?.(companion.scope_workspace_ids[0]!) ?? '1 workspace')
              : `${companion.scope_workspace_ids.length} workspaces`
      return { companion, note, disabled: !allowed }
    })
  const order = (row: MentionCandidate) => (row.companion.id === context.started_by ? 0 : row.disabled ? 2 : 1)
  return rows.sort((a, b) => order(a) - order(b) || Number(b.companion.name.toLowerCase().startsWith(needle)) - Number(a.companion.name.toLowerCase().startsWith(needle)))
}

/// Replaces the `@query` token with `@Name `.
export function acceptMention(draft: string, token: MentionToken, name: string): { draft: string; caret: number } {
  const insert = `@${name} `
  const next = draft.slice(0, token.start) + insert + draft.slice(token.end).replace(/^\s+/, '')
  return { draft: next, caret: token.start + insert.length }
}

/// A message that starts with `@Name` is a question for that companion.
/// Longest name wins, so "@Kai Two" beats "@Kai".
export function parseAsk(draft: string, companions: readonly Companion[]): { companion: Companion; text: string } | null {
  const trimmed = draft.trimStart()
  if (!trimmed.startsWith('@')) return null
  const body = trimmed.slice(1)
  const lower = body.toLowerCase()
  const match = [...companions]
    .sort((a, b) => b.name.length - a.name.length)
    .find((companion) => {
      const name = companion.name.toLowerCase()
      return lower.startsWith(name) && (body.length === name.length || /[\s,:]/.test(body[name.length]!))
    })
  if (!match) return null
  const rest = body.slice(match.name.length).replace(/^[\s,:]+/, '').trim()
  return rest ? { companion: match, text: rest } : null
}

export async function askCompanion(call: Call, id: string, text: string, context: { workspace_id: string; thread_id: string }) {
  return write(call, 'companion.ask', { id, text, context }, 'Could not ask the companion')
}

// ---- Needs you --------------------------------------------------------------------

/// Crew blockers stay private to the owning companion (no `blocked` card);
/// a parser drops any an older daemon still lists.
export type NeedsKind = 'approval' | 'routine_proposal' | 'workspace_request' | 'self_change' | 'decision'

export interface NeedsCard {
  kind: NeedsKind
  key: string
  companion_id: string
  title: string
  body: string
  meta: string
  workspace_id: string
  thread_id: string
  approval_id: string
  request_id: string
  schedule_id: string
  decision_id?: string
  waiting_on?: string
  relevance?: string
  /// `approval` cards resolve with `chat.turn.approve { turn_id, call_id }`.
  turn_id: string
  call_id: string
  /// `approval`: `body` leaves something out, so the card has no Approve.
  cut?: boolean
  /// The chat is on another connected machine: only its open pane can answer.
  pane_only?: boolean
  /// Set only when the card's chat lives on another machine.
  host?: ChatHost | null
}

const NEEDS_KINDS: readonly NeedsKind[] = ['approval', 'routine_proposal', 'workspace_request', 'self_change', 'decision']

export function parseNeedsCards(result: unknown): NeedsCard[] {
  const root = record(result)
  const rows = Array.isArray(root.cards) ? root.cards : Array.isArray(root.needs_you) ? root.needs_you : Array.isArray(root.items) ? root.items : []
  const out: NeedsCard[] = []
  for (const [index, raw] of (rows as unknown[]).entries()) {
    const row = record(raw)
    const kind = NEEDS_KINDS.includes(row.kind as NeedsKind) ? row.kind as NeedsKind : null
    if (!kind) continue
    const request_id = text(row.request_id)
    const schedule_id = text(row.schedule_id)
    const approval_id = text(row.approval_id)
    const decision_id = text(row.decision_id)
    const waiting_on = text(row.waiting_on)
    const relevance = text(row.relevance)
    const body = text(row.summary) || text(row.body) || text(row.prompt)
    const shown = kind === 'approval' ? approvalCardText(body, row.cut) : { text: body, cut: undefined }
    out.push({
      kind,
      key: text(row.id) || decision_id || request_id || schedule_id || approval_id || `${kind}-${index}`,
      companion_id: text(row.companion_id),
      title: text(row.title),
      body: shown.text,
      cut: shown.cut,
      meta: text(row.reason) || text(row.meta) || text(row.detail) || (kind === 'routine_proposal' ? text(row.schedule) : '') || (waiting_on ? `Waiting: ${waiting_on}` : ''),
      workspace_id: text(row.workspace_id),
      thread_id: text(row.thread_id),
      approval_id,
      request_id,
      schedule_id,
      decision_id,
      waiting_on,
      relevance,
      turn_id: text(row.turn_id),
      call_id: text(row.call_id),
      host: parseChatHost(row),
    })
  }
  return out
}

/// With structured questions (`chat.questions.v1`) the daemon projects each
/// human decision into `chat.question.list`, so its legacy `decision` card
/// would be a duplicate (Android `visibleCard`, iOS Needs you).
export const visibleNeeds = (cards: readonly NeedsCard[], structured: boolean): NeedsCard[] =>
  cards.filter((card) => !(structured && card.kind === 'decision'))

export const fetchNeeds = (call: Call, id?: string) =>
  read(call, 'companion.needs_you.list', id ? { id } : {}, parseNeedsCards)

/// Answers an approval card directly (no pane needed).
export async function answerApproval(call: Call, turn_id: string, call_id: string, decision: 'approve' | 'deny'): Promise<void> {
  const response = await call('chat.turn.approve', { turn_id, call_id, decision })
  if (failed(response)) throw new RpcError(response.error?.code ?? 'rpc_error', approvalRefusal(response.error))
}

export const resolveAccess = (call: Call, id: string, request_id: string, action: 'allow_once' | 'add' | 'deny') =>
  write(call, 'companion.access.resolve', { id, request_id, action }, 'Could not answer the request')

export const resolveRoutine = (call: Call, id: string, schedule_id: string, approve: boolean) =>
  write(call, 'companion.routine.resolve', { id, schedule_id, approve }, 'Could not answer the proposal')

export const updateDecision = (call: Call, companion_id: string, id: string, action: 'snooze' | 'unsnooze' | 'dismiss' | 'retire', snooze_ms?: number) =>
  write(call, 'companion.decision.update', snooze_ms !== undefined ? { companion_id, id, action, snooze_ms } : { companion_id, id, action }, 'Could not update the decision')

// ---- Activity ---------------------------------------------------------------------

export interface ActivityEvent {
  ts_ms: number
  kind: string
  summary: string
  thread_id: string
  workspace_id: string
  outcome: string
  host?: ChatHost | null
}

export function parseActivity(result: unknown): ActivityEvent[] {
  const rows = Array.isArray(record(result).events) ? (record(result).events as unknown[]) : []
  return rows.map((raw) => {
    const row = record(raw)
    return {
      ts_ms: num(row.ts_ms),
      kind: text(row.kind),
      summary: text(row.summary),
      thread_id: text(row.thread_id),
      workspace_id: text(row.workspace_id),
      outcome: text(row.outcome),
      host: parseChatHost(row),
    }
  }).filter((row) => row.summary || row.kind).sort((a, b) => b.ts_ms - a.ts_ms)
}

export const fetchActivity = (call: Call, id: string, limit = 100) =>
  read(call, 'companion.activity.list', { id, limit }, parseActivity)

const ACTIVITY_LABELS: Record<string, string> = {
  chat_opened: 'Opened a crew chat',
  crew_result: 'Crew result',
  routine_run: 'Routine ran',
  approval_requested: 'Asked for approval',
  approval_resolved: 'Approval answered',
  wake: 'Woke up',
  error: 'Error',
}
export const activityLabel = (kind: string) => ACTIVITY_LABELS[kind] ?? (kind ? kind.replace(/_/g, ' ') : 'Event')

// ---- Memory ---------------------------------------------------------------------

export type MemoryFile = 'soul' | 'user' | 'memory' | `topics/${string}`

export interface CompanionMemory {
  soul: string
  user: string
  memory: string
  topics: Array<{ name: string; body: string; fingerprint: string }>
  journal: Array<{ date: string; body: string }>
  /// Version of each file above; empty on a daemon that doesn't report them.
  fingerprints: { soul: string; user: string; memory: string }
}

export function parseMemory(result: unknown): CompanionMemory {
  const root = record(result)
  const rows = (value: unknown) => (Array.isArray(value) ? value : []).map(record)
  const prints = record(root.fingerprints)
  return {
    soul: text(root.soul),
    user: text(root.user),
    memory: text(root.memory),
    topics: rows(root.topics).map((row) => ({ name: text(row.name), body: text(row.body), fingerprint: text(row.fingerprint) })).filter((row) => row.name),
    journal: rows(root.journal).map((row) => ({ date: text(row.date), body: text(row.body) })).filter((row) => row.date),
    fingerprints: { soul: text(prints.soul), user: text(prints.user), memory: text(prints.memory) },
  }
}

export const MEMORY_MAX_BYTES = 64 * 1024

/// Remembered entries in a memory file: `- <text> <!-- mem:<id> -->` lines.
export function rememberedEntries(body: string): Array<{ memory_id: string; text: string }> {
  const out: Array<{ memory_id: string; text: string }> = []
  for (const line of body.split('\n')) {
    const match = /^\s*-\s+(.*?)\s*<!--\s*mem:([0-9a-f]{6,32})\s*-->\s*$/i.exec(line)
    if (match) out.push({ memory_id: match[2]!.toLowerCase(), text: match[1]! })
  }
  return out
}

/// Memory text for display, without the `<!-- mem:… -->` markers.
export const stripMemoryMarkers = (body: string) => body.replace(/\s*<!--\s*mem:[0-9a-f]{6,32}\s*-->/gi, '')

export const fetchMemory = (call: Call, id: string) => read(call, 'companion.memory.read', { id }, parseMemory)
/// `expected_fingerprint` is the version the edit started from: the daemon
/// refuses the save (`memory_conflict`) when the file changed since.
export const writeMemory = (call: Call, id: string, file: MemoryFile, body: string, expected_fingerprint: string) =>
  write(call, 'companion.memory.write', { id, file, body, ...(expected_fingerprint ? { expected_fingerprint } : {}) }, 'Could not save memory')
export const isMemoryConflict = (error: unknown): boolean => error instanceof RpcError && error.code === 'memory_conflict'
export const undoMemory = (call: Call, id: string, memory_id: string) =>
  write(call, 'companion.memory.undo', { id, memory_id }, 'Could not undo')

// ---- Skills ---------------------------------------------------------------------

export const SKILL_MAX_BYTES = 64 * 1024

export const utf8ByteLength = (value: string): number => new TextEncoder().encode(value).length

export interface CompanionSkill {
  name: string
  description: string
  path: string
  legacy: boolean
  other_files: number
  fingerprint: string | null
  problem: string | null
}

export interface CompanionSkillsList {
  skills: CompanionSkill[]
  total: number
}

export interface OpenedSkill {
  name: string
  path: string
  legacy: boolean
  content: string
  fingerprint: string
}

export interface SkillWriteResult {
  revision: number
  name: string
  fingerprint: string
}

export interface SkillRemoveResult {
  revision: number
  name: string
  legacy_remains: boolean
}

const nullableText = (value: unknown): string | null => (typeof value === 'string' && value.length > 0 ? value : null)

export function parseSkills(result: unknown): CompanionSkillsList {
  const root = record(result)
  const rows = Array.isArray(root.skills) ? (root.skills as unknown[]) : []
  const skills: CompanionSkill[] = []
  for (const raw of rows) {
    const row = record(raw)
    const name = text(row.name)
    if (!name) continue
    skills.push({
      name,
      description: text(row.description),
      path: text(row.path),
      legacy: row.legacy === true,
      other_files: Math.max(0, Math.floor(num(row.other_files))),
      fingerprint: nullableText(row.fingerprint),
      problem: nullableText(row.problem),
    })
  }
  return { skills, total: Math.max(skills.length, Math.floor(num(root.total))) }
}

export function parseOpenedSkill(result: unknown): OpenedSkill {
  const root = record(result)
  return {
    name: text(root.name),
    path: text(root.path),
    legacy: root.legacy === true,
    content: text(root.content),
    fingerprint: text(root.fingerprint),
  }
}

export function parseSkillWriteResult(result: unknown): SkillWriteResult {
  const root = record(result)
  return {
    revision: Math.floor(num(root.revision)),
    name: text(root.name),
    fingerprint: text(root.fingerprint),
  }
}

export function parseSkillRemoveResult(result: unknown): SkillRemoveResult {
  const root = record(result)
  return {
    revision: Math.floor(num(root.revision)),
    name: text(root.name),
    legacy_remains: root.legacy_remains === true,
  }
}

export function skillProblemLabel(problem: string | null): string | null {
  if (!problem) return null
  switch (problem) {
    case 'invalid_frontmatter': return 'Its header needs fixing'
    case 'name_mismatch': return "Its name doesn't match its folder"
    case 'too_large': return 'Too large to open'
    case 'invalid_utf8':
    case 'unreadable': return "Can't be read"
    default: return "Can't be read"
  }
}

export const isSkillConflict = (error: unknown): boolean => error instanceof RpcError && error.code === 'skill_conflict'

/// Classifies a settled async skill mutation reply against the currently active
/// companion and skill: `'active'` updates the open view and refetches;
/// `'same_companion'` only refetches the companion's list; `'stale'` is ignored.
export function skillReplyTarget(
  sent: { companionId: string; skillName: string },
  current: { companionId: string; skillName: string | null },
): 'active' | 'same_companion' | 'stale' {
  if (sent.companionId !== current.companionId) return 'stale'
  return sent.skillName === current.skillName ? 'active' : 'same_companion'
}

export const fetchSkills = (call: Call, id: string) =>
  read(call, 'companion.skill.list', { id }, parseSkills)

export const readSkill = (call: Call, id: string, name: string) =>
  read(call, 'companion.skill.read', { id, name }, parseOpenedSkill)

export const writeSkill = (call: Call, id: string, name: string, content: string, expected_fingerprint: string) =>
  writeResult(call, 'companion.skill.write', { id, name, content, expected_fingerprint }, 'Could not save skill', parseSkillWriteResult)

export const removeSkill = (call: Call, id: string, name: string) =>
  writeResult(call, 'companion.skill.remove', { id, name }, 'Could not remove skill', parseSkillRemoveResult)

export type SkillSaveOutcome =
  | { status: 'saved'; result: SkillWriteResult }
  | { status: 'too_large'; message: string }
  | { status: 'conflict'; message: string }
  | { status: 'error'; message: string }

/// Saves a skill draft with the fingerprint it was opened with, preserving the
/// caller's draft on conflict or any other error.
export async function saveSkillDraft(
  call: Call,
  id: string,
  name: string,
  draft: string,
  expected_fingerprint: string,
): Promise<SkillSaveOutcome> {
  if (utf8ByteLength(draft) > SKILL_MAX_BYTES) {
    return { status: 'too_large', message: 'Too long: skills are capped at 64 KB.' }
  }
  try {
    const result = await writeSkill(call, id, name, draft, expected_fingerprint)
    return { status: 'saved', result }
  } catch (error) {
    if (isSkillConflict(error)) {
      return { status: 'conflict', message: 'This skill changed since you opened it.' }
    }
    return { status: 'error', message: error instanceof Error ? error.message : 'Could not save skill' }
  }
}

// ---- Files ---------------------------------------------------------------------

export const COMPANION_FILES_CAPABILITY = 'companion.files.v1'
export const COMPANION_FILES_UNSUPPORTED = 'Update Verde on this machine to see shared files.'
export const COMPANION_FILES_MAX_ROWS = 1000
const MAX_EMPTY_FILE_PAGES = 25
const ATTACHMENT_CHUNK_BYTES = 512 * 1024
const ATTACHMENT_MAX_IMAGE_BYTES = 16 * 1024 * 1024

export type CompanionFileKind = 'path' | 'image' | 'attachment'
export type CompanionFileSender = 'companion' | 'user' | 'other'
export type CompanionFileState = 'available' | 'missing' | 'elsewhere'
export type CompanionFilesFilter = '' | 'companion' | 'user'

export interface CompanionFile {
  key: string
  kind: CompanionFileKind
  name: string
  path: string
  mime: string
  size: number | null
  shared_by: CompanionFileSender
  sender_name: string
  shared_at_ms: number | null
  earlier: boolean
  workspace_id: string
  local_thread_id: string
  message_id: string
  image_index: number | null
  attachment_id: string
  state: CompanionFileState
}

export interface CompanionFilesPage {
  files: CompanionFile[]
  next_cursor: string | null
}

const nullableNonNegInt = (value: unknown): number | null =>
  typeof value === 'number' && Number.isFinite(value) && value >= 0 ? Math.floor(value) : null

const nullablePosInt = (value: unknown): number | null =>
  typeof value === 'number' && Number.isFinite(value) && value > 0 ? Math.floor(value) : null

export function parseCompanionFiles(result: unknown): CompanionFilesPage {
  const root = record(result)
  const rows = Array.isArray(root.files) ? (root.files as unknown[]) : []
  const files: CompanionFile[] = []
  for (const raw of rows) {
    const row = record(raw)
    const key = text(row.key)
    if (!key) continue
    const path = text(row.path)
    const kind: CompanionFileKind =
      row.kind === 'path' || row.kind === 'image' || row.kind === 'attachment'
        ? row.kind
        : path ? 'path' : 'attachment'
    const shared_by: CompanionFileSender =
      row.shared_by === 'companion' || row.shared_by === 'user' || row.shared_by === 'other'
        ? row.shared_by
        : 'other'
    const state: CompanionFileState =
      row.state === 'available' || row.state === 'missing' || row.state === 'elsewhere'
        ? row.state
        : 'missing'
    const name = text(row.name) || (path ? fileCitationName(path) : '') || 'File'
    files.push({
      key,
      kind,
      name,
      path,
      mime: text(row.mime),
      size: nullableNonNegInt(row.size),
      shared_by,
      sender_name: text(row.sender_name),
      shared_at_ms: nullablePosInt(row.shared_at_ms),
      earlier: row.earlier === true,
      workspace_id: text(row.workspace_id),
      local_thread_id: text(row.local_thread_id) || text(row.thread_id),
      message_id: text(row.message_id),
      image_index: nullableNonNegInt(row.image_index),
      attachment_id: text(row.attachment_id),
      state,
    })
  }
  return { files, next_cursor: nullableText(root.next_cursor) }
}

export function fetchCompanionFiles(
  call: Call,
  id: string,
  options: { shared_by?: CompanionFilesFilter; cursor?: string | null; limit?: number } = {},
): Promise<R2Read<CompanionFilesPage>> {
  const params: Record<string, unknown> = { id }
  if (options.shared_by === 'companion' || options.shared_by === 'user') params.shared_by = options.shared_by
  if (options.cursor) params.cursor = options.cursor
  if (typeof options.limit === 'number' && Number.isFinite(options.limit)) params.limit = Math.floor(options.limit)
  return read(call, 'companion.file.list', params, parseCompanionFiles)
}

/// Filters out `elsewhere` rows (hidden on the web), de-duplicates by `key`
/// keeping the first (newest) entry, and enforces the row cap.
export function mergeCompanionFiles(
  existing: readonly CompanionFile[],
  incoming: readonly CompanionFile[],
  maxRows = COMPANION_FILES_MAX_ROWS,
): { files: CompanionFile[]; added: number } {
  const seen = new Set<string>()
  const out: CompanionFile[] = []
  for (const row of existing) {
    if (out.length >= maxRows) break
    if (row.state === 'elsewhere' || seen.has(row.key)) continue
    seen.add(row.key)
    out.push(row)
  }
  let added = 0
  for (const row of incoming) {
    if (out.length >= maxRows) break
    if (row.state === 'elsewhere' || seen.has(row.key)) continue
    seen.add(row.key)
    out.push(row)
    added += 1
  }
  return { files: out, added }
}

export type CompanionFilesPageLoad =
  | { status: 'ok'; files: CompanionFile[]; next_cursor: string | null }
  | { status: 'unsupported' }
  | { status: 'error'; message: string; next_cursor: string | null }
  | { status: 'stale' }

/// Loads the next visible page of companion files, automatically advancing
/// past pages that contain only hidden (`elsewhere`) or duplicate rows.
/// Drops the result immediately if `isCurrent()` turns false while waiting.
export async function loadCompanionFilesPage(
  call: Call,
  request: { id: string; shared_by: CompanionFilesFilter; cursor: string | null; limit?: number },
  existing: readonly CompanionFile[],
  isCurrent: () => boolean,
  maxRows = COMPANION_FILES_MAX_ROWS,
): Promise<CompanionFilesPageLoad> {
  let cursor = request.cursor
  let merged = existing
  let emptyPages = 0
  const visitedCursors = new Set<string>()
  if (cursor) visitedCursors.add(cursor)

  while (true) {
    const response = await fetchCompanionFiles(call, request.id, {
      shared_by: request.shared_by,
      cursor,
      limit: request.limit,
    })
    if (!isCurrent()) return { status: 'stale' }
    if (response.status === 'unsupported') return { status: 'unsupported' }
    if (response.status === 'error') return { status: 'error', message: response.message, next_cursor: cursor }

    const next = mergeCompanionFiles(merged, response.value.files, maxRows)
    merged = next.files
    const nextCursor = response.value.next_cursor
    const atCap = merged.length >= maxRows

    if (next.added > 0 || !nextCursor || atCap) {
      return { status: 'ok', files: [...merged], next_cursor: atCap ? null : nextCursor }
    }
    if (visitedCursors.has(nextCursor) || ++emptyPages >= MAX_EMPTY_FILE_PAGES) {
      return { status: 'ok', files: [...merged], next_cursor: null }
    }
    visitedCursors.add(nextCursor)
    cursor = nextCursor
  }
}

/// Whether a file row is an image or video (from kind, mime, path or name).
export function fileMediaKind(file: Pick<CompanionFile, 'kind' | 'mime' | 'path' | 'name'>): 'image' | 'video' | null {
  if (file.kind === 'image') return 'image'
  const mime = file.mime.toLowerCase()
  if (mime.startsWith('image/')) return 'image'
  if (mime.startsWith('video/')) return 'video'
  return mediaKind(file.path) ?? mediaKind(file.name)
}

/// Whether clicking a row opens a viewer/player.
export function canOpenCompanionFile(file: CompanionFile): boolean {
  if (file.state !== 'available') return false
  if (file.kind === 'path') return Boolean(file.path)
  if (file.kind === 'image') {
    return Boolean(file.workspace_id && file.local_thread_id && file.message_id && file.image_index !== null)
  }
  return Boolean(file.attachment_id && file.workspace_id && file.local_thread_id && fileMediaKind(file) === 'video')
}

const MIME_TYPE_LABELS: Record<string, string> = {
  'application/pdf': 'PDF',
  'text/plain': 'TXT',
  'text/markdown': 'MD',
  'application/json': 'JSON',
  'image/jpeg': 'JPEG',
  'image/png': 'PNG',
  'image/webp': 'WEBP',
  'image/gif': 'GIF',
  'image/svg+xml': 'SVG',
  'video/mp4': 'MP4',
  'video/quicktime': 'MOV',
  'video/webm': 'WEBM',
}

/// Short uppercase file type label (e.g. "PNG", "PDF", "MP4"), or "" if unknown.
export function companionFileTypeLabel(file: Pick<CompanionFile, 'name' | 'path' | 'mime'>): string {
  const ext = extOf(file.name) || extOf(file.path)
  if (ext && /^[a-z0-9]{1,6}$/.test(ext)) return ext.toUpperCase()
  const mime = file.mime.toLowerCase().split(';')[0]!.trim()
  if (MIME_TYPE_LABELS[mime]) return MIME_TYPE_LABELS[mime]!
  const slash = mime.indexOf('/')
  if (slash > 0) {
    const sub = mime.slice(slash + 1).replace(/^x-/, '')
    if (/^[a-z0-9]{1,6}$/.test(sub)) return sub.toUpperCase()
  }
  return ''
}

/// Compact human-readable byte size, or "" when null/unknown.
export function formatFileSize(bytes: number | null): string {
  if (bytes === null || !Number.isFinite(bytes) || bytes < 0) return ''
  if (bytes < 1024) return `${Math.floor(bytes)} B`
  const units = ['KB', 'MB', 'GB', 'TB']
  let value = bytes / 1024
  let unit = 0
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024
    unit += 1
  }
  const rounded = value >= 10 ? Math.round(value) : Math.round(value * 10) / 10
  return `${rounded} ${units[unit]!}`
}

export function companionFileSenderLabel(file: Pick<CompanionFile, 'shared_by' | 'sender_name'>, companionName: string): string {
  if (file.shared_by === 'user') return 'You'
  if (file.shared_by === 'companion') return companionName
  return file.sender_name
}

/// Second line of a Files row:
/// - available: `<who> · <TYPE> · <size> · <when>` (+ `Earlier conversation` when earlier)
/// - missing: `<who> · No longer available` (+ `Earlier conversation` when earlier)
export function companionFileMeta(file: CompanionFile, companionName: string, now = Date.now()): string {
  const who = companionFileSenderLabel(file, companionName)
  if (file.state === 'missing') {
    return [who, 'No longer available', file.earlier ? 'Earlier conversation' : ''].filter(Boolean).join(' · ')
  }
  const type = companionFileTypeLabel(file)
  const size = formatFileSize(file.size)
  const when = file.shared_at_ms ? relativeTime(file.shared_at_ms, now) : ''
  return [who, type, size, when, file.earlier ? 'Earlier conversation' : ''].filter(Boolean).join(' · ')
}

function relativeTimeLong(ms: number, now = Date.now()): string {
  if (!ms) return ''
  const abs = Math.abs(ms - now)
  if (abs < 60_000) return 'just now'
  if (abs < 3_600_000) {
    const minutes = Math.max(1, Math.round(abs / 60_000))
    return `${minutes} ${minutes === 1 ? 'minute' : 'minutes'} ago`
  }
  if (abs < 86_400_000) {
    const hours = Math.max(1, Math.round(abs / 3_600_000))
    return `${hours} ${hours === 1 ? 'hour' : 'hours'} ago`
  }
  const days = Math.max(1, Math.round(abs / 86_400_000))
  return `${days} ${days === 1 ? 'day' : 'days'} ago`
}

/// Accessible label for a Files row, e.g. "Image x.png, from Hazel, 2 hours ago".
export function companionFileAriaLabel(file: CompanionFile, companionName: string, now = Date.now()): string {
  const media = fileMediaKind(file)
  const noun = media === 'image' ? 'Image' : media === 'video' ? 'Video' : 'File'
  const who = companionFileSenderLabel(file, companionName)
  const from = who === 'You' ? 'from you' : who ? `from ${who}` : ''
  const parts = [`${noun} ${file.name}`, from]
  if (file.state === 'missing') {
    parts.push('no longer available')
  } else if (file.shared_at_ms) {
    parts.push(relativeTimeLong(file.shared_at_ms, now))
  }
  if (file.earlier) parts.push('earlier conversation')
  return parts.filter(Boolean).join(', ')
}

export type AttachmentImageRead =
  | { status: 'ok'; blob: Blob; mime: string; bytes: number }
  | { status: 'too_large' }
  | { status: 'error'; message: string }

function decodeBase64(encoded: string): Uint8Array {
  const binary = atob(encoded)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i)
  return bytes
}

/// Reads an attached image from `chat.attachment.read` in bounded chunks.
export async function readChatAttachmentImage(
  call: Call,
  target: { workspace_id: string; local_thread_id: string; message_id: string; index: number },
  maxBytes = ATTACHMENT_MAX_IMAGE_BYTES,
): Promise<AttachmentImageRead> {
  const chunks: BlobPart[] = []
  let offset = 0
  let total = 0
  let mime = 'image/png'

  while (true) {
    const response = await call('chat.attachment.read', {
      workspace_id: target.workspace_id,
      local_thread_id: target.local_thread_id,
      message_id: target.message_id,
      index: target.index,
      offset,
      length: ATTACHMENT_CHUNK_BYTES,
    })
    if (failed(response)) {
      return { status: 'error', message: response.error?.message ?? 'Could not load image' }
    }
    const payload = record(unwrapResult<unknown>(response))
    const reportedMime = text(payload.mime)
    if (reportedMime) mime = reportedMime
    const totalBytes = nullableNonNegInt(payload.total_bytes) ?? 0
    if (totalBytes <= 0) return { status: 'error', message: 'Image is empty' }
    if (totalBytes > maxBytes) return { status: 'too_large' }
    total = totalBytes
    const encoded = text(payload.data)
    if (!encoded) return { status: 'error', message: 'Image data missing' }
    const bytes = decodeBase64(encoded)
    if (bytes.byteLength === 0) return { status: 'error', message: 'Image data missing' }
    chunks.push(bytes as BlobPart)
    offset += bytes.byteLength
    if (offset >= total) break
  }

  return { status: 'ok', blob: new Blob(chunks, { type: mime }), mime, bytes: offset }
}

// ---- Routines (schedule.*) ------------------------------------------------------

export interface Routine {
  id: string
  name: string
  prompt: string
  enabled: boolean
  /// 'proposed' while waiting for the user's approval (R2.1 propose_routine).
  state: string
  next_run_ms: number
  last_run_ms: number
  last_status: string
  run_count: number
  repeat: string
}

function repeatLabel(raw: unknown): string {
  const row = record(raw)
  switch (row.kind) {
    case 'once': return 'Once'
    case 'interval': {
      const minutes = num(row.every_minutes)
      return minutes % 60 === 0 ? `Every ${minutes / 60 === 1 ? 'hour' : `${minutes / 60} hours`}` : `Every ${minutes} min`
    }
    case 'daily': return `Daily at ${text(row.time)}`
    case 'cron': return text(row.expr) || 'Custom'
    default: return text(row.cron) || ''
  }
}

/// A companion's routines from `schedule.list`: those reporting to its thread,
/// targeting it, or created by it.
export function companionRoutines(result: unknown, companion: Pick<Companion, 'id' | 'thread_id'>): Routine[] {
  const rows = Array.isArray(record(result).schedules) ? (record(result).schedules as unknown[]) : []
  const out: Routine[] = []
  for (const raw of rows) {
    const row = record(raw)
    const target = record(row.target)
    const mine = (companion.thread_id && (row.parent_thread_id === companion.thread_id || target.thread_id === companion.thread_id)) ||
      text(row.companion_id) === companion.id || text(row.created_by).includes(companion.id)
    if (!mine) continue
    out.push({
      id: text(row.id),
      name: text(row.name) || text(row.title) || 'Routine',
      prompt: text(row.prompt),
      enabled: row.enabled !== false,
      state: text(row.state) || (row.proposed === true ? 'proposed' : ''),
      next_run_ms: num(row.next_run_ms),
      last_run_ms: num(row.last_run_ms),
      last_status: text(row.last_status),
      run_count: num(row.run_count),
      repeat: repeatLabel(row.repeat) || text(row.schedule),
    })
  }
  return out
}

export const fetchRoutines = (call: Call, companion: Pick<Companion, 'id' | 'thread_id'>) =>
  read(call, 'schedule.list', {}, (result) => companionRoutines(result, companion))
export const setRoutineEnabled = (call: Call, id: string, enabled: boolean) =>
  write(call, 'schedule.update', { id, enabled }, 'Could not update the routine')
export const runRoutine = (call: Call, id: string) => write(call, 'schedule.run', { id }, 'Could not run the routine')

/// The NEXT UP card: the soonest enabled, non-proposed routine.
export function nextUp(routines: readonly Routine[]): Routine | null {
  return routines
    .filter((row) => row.enabled && row.state !== 'proposed' && row.next_run_ms > 0)
    .sort((a, b) => a.next_run_ms - b.next_run_ms)[0] ?? null
}

/// Relative time for activity and routine rows ("3m ago", "in 2h").
export function relativeTime(ms: number, now = Date.now()): string {
  if (!ms) return ''
  const delta = ms - now
  const abs = Math.abs(delta)
  const unit = abs < 60_000 ? 'now' : abs < 3_600_000 ? `${Math.round(abs / 60_000)}m` : abs < 86_400_000 ? `${Math.round(abs / 3_600_000)}h` : `${Math.round(abs / 86_400_000)}d`
  if (unit === 'now') return 'just now'
  return delta > 0 ? `in ${unit}` : `${unit} ago`
}

// ---- Inline transcript items (crew cards, "Remembered" chips) ---------------------

/// Places time-stamped extras among transcript items: each extra goes before the
/// first item that is newer than it. An item without a time (a streaming row)
/// takes the previous item's time, so it stays with its turn.
export function interleaveByTime<I, E extends { ts_ms: number }>(
  items: readonly I[],
  extras: readonly E[],
  timeOf: (item: I) => number | null | undefined,
): Array<{ item: I } | { extra: E }> {
  const pending = [...extras].sort((a, b) => a.ts_ms - b.ts_ms)
  const out: Array<{ item: I } | { extra: E }> = []
  let next = 0
  let last = Number.NEGATIVE_INFINITY
  for (const item of items) {
    const time = timeOf(item)
    if (typeof time === 'number' && time > 0) last = Math.max(last, time)
    while (next < pending.length && pending[next]!.ts_ms < last) out.push({ extra: pending[next++]! })
    out.push({ item })
  }
  while (next < pending.length) out.push({ extra: pending[next++]! })
  return out
}

/// When a crew chat started: the activity `chat_opened` event, else the link's
/// creation time, else its last update.
export function crewStartedAt(entry: CrewEntry, events: readonly ActivityEvent[]): number {
  const opened = events.find((event) => event.kind === 'chat_opened' && event.thread_id === entry.thread_id &&
    (!event.workspace_id || event.workspace_id === entry.workspace_id))
  return opened?.ts_ms || entry.created_at_ms || entry.updated_at_ms
}

/// A `remember` tool call in the transcript → the remembered text and its id.
export function rememberedFromMessage(message: { role: string; author: string; body: string; tool_call_status?: string | null }):
  { memory_id: string; text: string; topic: string } | null {
  if (message.role !== 'system') return null
  if (message.tool_call_status === 'failed') return null
  const header = `${message.author}\n${message.body.slice(0, 200)}`.toLowerCase()
  if (!/remember/.test(header)) return null
  const id = /"memory_id"\s*:\s*"([0-9a-f]{6,32})"/i.exec(message.body)
  if (!id) return null
  const text = /"text"\s*:\s*"((?:[^"\\]|\\.)*)"/.exec(message.body)
  const topic = /"topic"\s*:\s*"((?:[^"\\]|\\.)*)"/.exec(message.body)
  const decode = (raw: string | undefined) => {
    if (!raw) return ''
    try { return JSON.parse(`"${raw}"`) as string } catch { return raw }
  }
  return { memory_id: id[1]!.toLowerCase(), text: decode(text?.[1]), topic: decode(topic?.[1]) }
}

// ---- Self tools (Revision R5) ---------------------------------------------------------

export type SelfToolChip =
  | { kind: 'personality'; label: string }
  | { kind: 'profile'; label: string }
  | { kind: 'setup_done'; label: string }

const SELF_TOOLS = ['update_soul', 'update_user', 'update_profile', 'finish_setup'] as const

/// A self-tool call in the transcript → its chip ("✏️ Updated personality",
/// "✏️ Updated what <name> knows about you", "✏️ Renamed to X", "✏️ Changed
/// look", "✅ Setup done"). Failed calls get none.
export function selfToolChip(message: { role: string; author: string; body: string; tool_call_status?: string | null }, name = 'it'): SelfToolChip | null {
  if (message.role !== 'system' || message.tool_call_status === 'failed') return null
  const header = `${message.author}\n${message.body.slice(0, 240)}`.toLowerCase()
  const tool = SELF_TOOLS.find((name) => new RegExp(`(^|[^a-z])${name}(?![a-z_])`).test(header))
  if (!tool || toolRefused(message)) return null
  if (tool === 'finish_setup') return { kind: 'setup_done', label: '✅ Setup done' }
  if (tool === 'update_soul') return { kind: 'personality', label: '✏️ Updated personality' }
  if (tool === 'update_user') return { kind: 'personality', label: `✏️ Updated what ${name} knows about you` }
  const field = (key: string) => {
    const match = new RegExp(`"${key}"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)"`).exec(message.body)
    if (!match) return ''
    try { return JSON.parse(`"${match[1]}"`) as string } catch { return match[1]! }
  }
  const renamed = field('name')
  if (renamed) return { kind: 'profile', label: `✏️ Renamed to ${renamed}` }
  if (field('look') || field('shape') || field('color')) return { kind: 'profile', label: '✏️ Changed look' }
  return { kind: 'profile', label: '✏️ Updated profile' }
}

export const resolveSelfChange = (call: Call, id: string, request_id: string, approve: boolean) =>
  write(call, 'companion.self_change.resolve', { id, request_id, approve }, 'Could not answer the request')

// ---- Sidebar "Needs you" row ----------------------------------------------------------

/// The sidebar total: approvals the web sees, or the companions' own counts,
/// whichever is larger (approvals on companion crew are in both).
export function needsYouTotal(approvals: number, companions: ReadonlyArray<{ needs_you: number }>): number {
  return Math.max(approvals, companions.reduce((sum, row) => sum + Math.max(0, row.needs_you), 0))
}

/// The row only exists while something needs the user (no space or tab stop at 0).
export const showNeedsYouRow = (total: number) => total > 0
