/// Structured "Needs you" questions (`ask_user` / `chat.question.*`), the web
/// side of desktop `state/questions.zig`, Android `Questions.kt` and iOS
/// `Questions.swift`. Pure helpers and thin RPC wrappers that take an injected
/// `call`, so everything is unit-testable without a daemon.
///
/// Wire contract (daemon `chat_questions.zig`, `question_form.zig`):
/// - `chat.question.list {}` → `{ items: Card[] }`, every open human card;
///   `{ thread_id }` adds that conversation's resolved history.
/// - `chat.question.answer { id, answers }` resolves a card; with
///   `{ id, answers: [], action }` it snoozes, dismisses or delegates. Both
///   return the card with its new `status`. `delegate` may carry `remember`
///   (the scope of the card's own `remember` offer) on `companion.delegation.v1`.

import { unwrapResult } from './live'
import type { RpcEnvelope } from './types'

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

/// Advertised in `core.status` `runtime_capabilities` by daemons that serve
/// structured questions (`protocol.CHAT_QUESTIONS_CAPABILITY`).
export const QUESTIONS_CAPABILITY = 'chat.questions.v1'
/// Standing "let this companion decide" preferences and their audit log.
export const DELEGATION_CAPABILITY = 'companion.delegation.v1'
/// The daemon's per-answer limit for `other` and `text`, in UTF-8 bytes.
export const MAX_INPUT_BYTES = 1600

export type QuestionKind = 'single' | 'multi' | 'yes_no' | 'text'
export type QuestionAction = 'snooze' | 'dismiss' | 'delegate'
export type QuestionStatus = 'open' | 'resolved' | 'snoozed' | 'dismissed' | 'delegated'

export interface QuestionOption {
  id: string
  label: string
  description: string
  recommended: boolean
}

export interface Question {
  id: string
  question: string
  kind: QuestionKind
  options: QuestionOption[]
  allow_other: boolean
  default: string[]
}

export interface QuestionAnswer {
  id: string
  selected: string[]
  other?: string
  text?: string
}

/// The conversation that asked, before it was moved to its companion.
export interface QuestionSource {
  workspace_id: string
  workspace_label: string
  thread_id: string
  title: string
  runtime_id: string
}

/// What the daemon offers to remember when this card is delegated. Only `label`
/// and `preview` are shown; the rest goes back unchanged.
export interface RememberOffer {
  companion_id: string
  runtime_id: string
  workspace_id: string
  workspace_label: string
  decision_type: string
  label: string
  preview: string
}
export interface RememberScope { runtime_id: string; workspace_id: string; decision_type: string }

export interface QuestionCard {
  id: string
  thread_id: string
  workspace_id: string
  turn_id: string
  title: string
  status: QuestionStatus
  questions: Question[]
  answers: QuestionAnswer[] | null
  ask: string
  why: string
  companion_id: string
  companion_name: string
  companion_thread_id: string
  context_message_id: string
  actions: string[]
  /// 0 on daemons that do not report it.
  created_at_ms: number
  updated_at_ms: number
  /// `companion` for a companion's own question, `crew` for one it passed on.
  origin: string
  source: QuestionSource | null
  decision_type: string
  escalation_reason: string
  /// Listed and counted, but never announced.
  quiet: boolean
  remember: RememberOffer | null
  /// `user` or `companion` once resolved; "" when unknown.
  decided_by: string
  /// The paired machine this card came from; absent for this machine's cards.
  runtime_id?: string
  host_label?: string
}

const KINDS: readonly QuestionKind[] = ['single', 'multi', 'yes_no', 'text']
const STATUSES: readonly QuestionStatus[] = ['open', 'resolved', 'snoozed', 'dismissed', 'delegated']
/// Visual and keyboard order of the secondary actions (desktop and native).
export const ACTIONS: readonly QuestionAction[] = ['delegate', 'snooze', 'dismiss']

const text = (value: unknown): string => (typeof value === 'string' ? value : '')
const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {}
const millis = (value: unknown): number => (typeof value === 'number' && Number.isFinite(value) ? Math.max(0, value) : 0)
const strings = (value: unknown): string[] => (Array.isArray(value) ? value.filter((row): row is string => typeof row === 'string') : [])

function parseQuestion(raw: unknown): Question | null {
  const row = record(raw)
  const id = text(row.id)
  const kind = KINDS.includes(row.kind as QuestionKind) ? row.kind as QuestionKind : null
  if (!id || !kind) return null
  const options = (Array.isArray(row.options) ? row.options : []).flatMap((value): QuestionOption[] => {
    const option = record(value)
    const option_id = text(option.id)
    if (!option_id) return []
    return [{ id: option_id, label: text(option.label) || option_id, description: text(option.description), recommended: option.recommended === true }]
  })
  // Older daemons may omit the normalized yes/no options.
  const normalized = kind === 'yes_no' && options.length === 0
    ? [{ id: 'yes', label: 'Yes', description: '', recommended: false }, { id: 'no', label: 'No', description: '', recommended: false }]
    : options
  return { id, question: text(row.question), kind, options: normalized, allow_other: kind !== 'text' && row.allow_other === true, default: strings(row.default) }
}

function parseAnswer(raw: unknown): QuestionAnswer | null {
  const row = record(raw)
  const id = text(row.id)
  if (!id) return null
  const answer: QuestionAnswer = { id, selected: strings(row.selected) }
  if (typeof row.other === 'string') answer.other = row.other
  if (typeof row.text === 'string') answer.text = row.text
  return answer
}

function parseSource(raw: unknown): QuestionSource | null {
  const row = record(raw)
  const source = {
    workspace_id: text(row.workspace_id), workspace_label: text(row.workspace_label), thread_id: text(row.thread_id),
    title: text(row.title), runtime_id: text(row.runtime_id),
  }
  return source.workspace_id || source.thread_id || source.title ? source : null
}

/// Null unless the offer is whole: a scope the user cannot read is not offered.
/// An empty `runtime_id` means this machine (local daemon).
function parseRemember(raw: unknown): RememberOffer | null {
  const row = record(raw)
  const offer = {
    companion_id: text(row.companion_id), runtime_id: text(row.runtime_id), workspace_id: text(row.workspace_id),
    workspace_label: text(row.workspace_label), decision_type: text(row.decision_type), label: text(row.label), preview: text(row.preview),
  }
  return offer.workspace_id && offer.decision_type && offer.preview ? offer : null
}

export function parseQuestionCard(raw: unknown): QuestionCard | null {
  const row = record(raw)
  const id = text(row.id)
  const status = STATUSES.includes(row.status as QuestionStatus) ? row.status as QuestionStatus : null
  const questions = (Array.isArray(row.questions) ? row.questions : []).map(parseQuestion)
  if (!id || !status || questions.length === 0 || questions.some((q) => q === null)) return null
  return {
    id,
    thread_id: text(row.thread_id),
    workspace_id: text(row.workspace_id),
    turn_id: text(row.turn_id),
    title: text(row.title),
    status,
    questions: questions as Question[],
    answers: Array.isArray(row.answers) ? row.answers.map(parseAnswer).filter((a): a is QuestionAnswer => a !== null) : null,
    ask: text(row.ask),
    why: text(row.why),
    companion_id: text(row.companion_id),
    companion_name: text(row.companion_name),
    companion_thread_id: text(row.companion_thread_id),
    context_message_id: text(row.context_message_id),
    actions: strings(row.actions),
    created_at_ms: millis(row.created_at_ms),
    updated_at_ms: millis(row.updated_at_ms),
    origin: text(row.origin),
    source: parseSource(row.source),
    decision_type: text(row.decision_type),
    escalation_reason: text(row.escalation_reason),
    quiet: row.quiet === true,
    remember: parseRemember(row.remember),
    decided_by: text(row.decided_by),
  }
}

export function parseQuestionList(result: unknown): QuestionCard[] {
  const items = record(result).items
  return (Array.isArray(items) ? items : []).map(parseQuestionCard).filter((card): card is QuestionCard => card !== null)
}

/// Keeps the object of every unchanged card, so a poll never rebuilds the form
/// someone is typing in.
export function keepCards(previous: readonly QuestionCard[], next: readonly QuestionCard[]): QuestionCard[] {
  const known = new Map(previous.map((card) => [cardKey(card), card]))
  return next.map((card) => {
    const old = known.get(cardKey(card))
    return old && JSON.stringify(old) === JSON.stringify(card) ? old : card
  })
}

/// Whether `core.status` / `core.capabilities` advertises structured questions.
export function supportsQuestions(result: unknown): boolean {
  return strings(record(result).runtime_capabilities).includes(QUESTIONS_CAPABILITY)
}

/// Whether the same report advertises standing delegation preferences.
export function supportsDelegation(result: unknown): boolean {
  return strings(record(result).runtime_capabilities).includes(DELEGATION_CAPABILITY)
}

// ---- Card helpers ------------------------------------------------------------------

/// A card's identity across machines: IDs are only unique on their own host.
export const cardKey = (card: Pick<QuestionCard, 'id' | 'runtime_id'>) => (card.runtime_id ? `${card.runtime_id}\u0000${card.id}` : card.id)

/// The conversation that holds the card (the companion's for escalations).
export const contextThread = (card: QuestionCard) => card.companion_thread_id || card.thread_id

export const belongsTo = (card: QuestionCard, workspace_id: string, thread_id: string) =>
  card.workspace_id === workspace_id && contextThread(card) === thread_id

/// A companion's open questions, on its own conversation (Android `companionQuestions`).
export const companionQuestions = (cards: readonly QuestionCard[], row: { id: string; thread_id: string }) =>
  cards.filter((card) => card.status === 'open' && !card.runtime_id && card.companion_id === row.id && (!row.thread_id || contextThread(card) === row.thread_id))

export const offers = (card: QuestionCard, action: QuestionAction) => card.status === 'open' && card.actions.includes(action)

export const actionLabel = (action: QuestionAction, companion_name: string) =>
  action === 'snooze' ? 'Snooze' : action === 'dismiss' ? 'Dismiss' : `Let ${companion_name.trim() || 'your companion'} decide`

/// The status a successful reply must carry.
export const expectedStatus = (action?: QuestionAction): QuestionStatus =>
  action === 'snooze' ? 'snoozed' : action === 'dismiss' ? 'dismissed' : action === 'delegate' ? 'delegated' : 'resolved'

/// "Moss decided", or how the user's own answer reads.
export const answeredLabel = (card: QuestionCard) =>
  card.decided_by === 'companion' ? `${card.companion_name.trim() || 'Your companion'} decided` : 'Answered'

/// "Shovel Builder · Level design": where a card came from, without its owner.
export function questionPlace(card: QuestionCard, fallback: { workspace?: string; chat?: string } = {}): string {
  const workspace = card.source?.workspace_label || fallback.workspace || ''
  const chat = card.source?.title || fallback.chat || ''
  return [workspace, chat].filter(Boolean).join(' · ')
}

/// Show a question's own prompt only when the card's ask or title does not
/// already say it (a rewritten ask replaces a lone crew prompt).
export const showPrompt = (card: QuestionCard, q: Question) =>
  Boolean(q.question) && q.question !== card.ask && q.question !== card.title

/// One line for an answered card: "Yes · Red, Blue, Green · Brook".
export function answerSummary(card: QuestionCard): string {
  return card.questions.flatMap((q) => {
    const answer = card.answers?.find((row) => row.id === q.id)
    if (!answer) return []
    const labels = answer.selected.map((id) => q.options.find((option) => option.id === id)?.label ?? id)
    const parts = [...labels, ...[answer.other, answer.text].filter((value): value is string => Boolean(value))]
    return parts.length > 0 ? [parts.join(', ')] : []
  }).join(' · ').replace(/\s*\n\s*/g, ' ')
}

// ---- Drafts ------------------------------------------------------------------------

/// One question's in-progress answer. `other` is the "Other" choice; `input`
/// holds its text, or the answer of a `text` question.
export interface QuestionDraft {
  selected: string[]
  other: boolean
  input: string
}

export function initialDraft(q: Question): QuestionDraft {
  const valid = new Set(q.options.map((option) => option.id))
  const selected = q.default.filter((id) => valid.has(id))
  return { selected: q.kind === 'multi' ? selected : selected.slice(0, 1), other: false, input: '' }
}

/// Picks an option (`null` is "Other"). Radio groups replace the choice;
/// checkboxes toggle, and Other is additive for them.
export function choose(draft: QuestionDraft, q: Question, option: string | null): QuestionDraft {
  if (option === null && !q.allow_other) return draft
  if (option !== null && !q.options.some((row) => row.id === option)) return draft
  if (q.kind !== 'multi') return option === null ? { ...draft, selected: [], other: true } : { ...draft, selected: [option], other: false }
  if (option === null) return { ...draft, other: !draft.other }
  const selected = draft.selected.includes(option) ? draft.selected.filter((id) => id !== option) : [...draft.selected, option]
  return { ...draft, selected: q.options.map((row) => row.id).filter((id) => selected.includes(id)) }
}

export const byteLength = (value: string) => new TextEncoder().encode(value).length
export const inputTooLong = (draft: QuestionDraft) => byteLength(draft.input.trim()) > MAX_INPUT_BYTES

/// The wire answer, or null while the question is incomplete or invalid.
export function draftAnswer(draft: QuestionDraft, q: Question): QuestionAnswer | null {
  const input = draft.input.trim()
  if (inputTooLong(draft) || input.includes('\0')) return null
  if (q.kind === 'text') return input ? { id: q.id, selected: [], text: input } : null
  if (draft.selected.some((id) => !q.options.some((option) => option.id === id))) return null
  if (draft.other && (!q.allow_other || !input)) return null
  const count = draft.selected.length + (draft.other ? 1 : 0)
  if (count === 0 || (q.kind !== 'multi' && count !== 1)) return null
  return draft.other ? { id: q.id, selected: [...draft.selected], other: input } : { id: q.id, selected: [...draft.selected] }
}

/// Every answer, in question order, or null while any is incomplete.
export function cardAnswers(card: QuestionCard, drafts: Readonly<Record<string, QuestionDraft>> | undefined): QuestionAnswer[] | null {
  const answers: QuestionAnswer[] = []
  for (const q of card.questions) {
    const answer = draftAnswer(drafts?.[q.id] ?? initialDraft(q), q)
    if (!answer) return null
    answers.push(answer)
  }
  return answers
}

// ---- RPC ---------------------------------------------------------------------------

export type QuestionListRead = { status: 'ok'; cards: QuestionCard[] } | { status: 'unsupported' } | { status: 'error'; message: string }

const UNSUPPORTED = new Set(['unknown_method', 'method_not_found', 'capability_unavailable', 'forbidden'])

export async function listQuestions(call: Call, thread_id?: string): Promise<QuestionListRead> {
  try {
    const response = await call('chat.question.list', thread_id ? { thread_id } : {})
    if (UNSUPPORTED.has(response.error?.code ?? '')) return { status: 'unsupported' }
    if (response.error || response.ok === false) return { status: 'error', message: response.error?.message ?? 'Could not load questions' }
    return { status: 'ok', cards: parseQuestionList(unwrapResult(response)) }
  } catch (error) {
    return { status: 'error', message: error instanceof Error ? error.message : 'Could not load questions' }
  }
}

export const answerParams = (id: string, answers: QuestionAnswer[]) => ({ id, answers })
export const actionParams = (id: string, action: QuestionAction, remember?: RememberScope | null) =>
  ({ id, answers: [], action, ...(remember && action === 'delegate' ? { remember } : {}) })
export const rememberScope = (offer: RememberOffer): RememberScope =>
  ({ runtime_id: offer.runtime_id, workspace_id: offer.workspace_id, decision_type: offer.decision_type })

export type QuestionReply = { answers: QuestionAnswer[] } | { action: QuestionAction; remember?: RememberScope | null }

/// A refused reply, with the daemon's code so callers can tell "already
/// answered" and "the scope moved" from a failure worth retrying.
export class QuestionError extends Error {
  readonly code: string
  constructor(code: string, message: string) {
    super(message)
    this.name = 'QuestionError'
    this.code = code
  }
}
const GONE = new Set(['invalid_state', 'resource_not_found', 'not_found', 'conflict'])
/// The card may be settled already; a fresh list tells.
export const maybeAnswered = (error: unknown) => error instanceof QuestionError && GONE.has(error.code)
export const scopeChanged = (error: unknown) => error instanceof QuestionError && error.code === 'scope_changed'
export const ALREADY_ANSWERED = 'Already answered'
export const SCOPE_CHANGED = 'What would be remembered has changed. Nothing was sent. Check the choice again.'

/// Submits answers or a secondary action and returns the updated card. Throws
/// unless the daemon confirms this card with the expected status.
export async function sendQuestion(call: Call, card: QuestionCard, reply: QuestionReply): Promise<QuestionCard> {
  const action = 'action' in reply ? reply.action : undefined
  if (action && !offers(card, action)) throw new Error('This request no longer offers that action.')
  const response = await call('chat.question.answer', action ? actionParams(card.id, action, (reply as { remember?: RememberScope | null }).remember) : answerParams(card.id, (reply as { answers: QuestionAnswer[] }).answers))
  if (response.error || response.ok === false) {
    const code = response.error?.code ?? ''
    throw new QuestionError(code, code === 'scope_changed' ? SCOPE_CHANGED : response.error?.message || 'Could not send. Your answers are saved here. Try again.')
  }
  const result = parseQuestionCard(unwrapResult(response))
  if (!result || result.id !== card.id || result.status !== expectedStatus(action)) throw new Error('Could not confirm your answer. Check the conversation before trying again.')
  return result
}
