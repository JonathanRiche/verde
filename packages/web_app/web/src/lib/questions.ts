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
///   return the card with its new `status`.

import { unwrapResult } from './live'
import type { RpcEnvelope } from './types'

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

/// Advertised in `core.status` `runtime_capabilities` by daemons that serve
/// structured questions (`protocol.CHAT_QUESTIONS_CAPABILITY`).
export const QUESTIONS_CAPABILITY = 'chat.questions.v1'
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
}

const KINDS: readonly QuestionKind[] = ['single', 'multi', 'yes_no', 'text']
const STATUSES: readonly QuestionStatus[] = ['open', 'resolved', 'snoozed', 'dismissed', 'delegated']
/// Visual and keyboard order of the secondary actions (desktop and native).
export const ACTIONS: readonly QuestionAction[] = ['delegate', 'snooze', 'dismiss']

const text = (value: unknown): string => (typeof value === 'string' ? value : '')
const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {}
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
  }
}

export function parseQuestionList(result: unknown): QuestionCard[] {
  const items = record(result).items
  return (Array.isArray(items) ? items : []).map(parseQuestionCard).filter((card): card is QuestionCard => card !== null)
}

/// Whether `core.status` / `core.capabilities` advertises structured questions.
export function supportsQuestions(result: unknown): boolean {
  return strings(record(result).runtime_capabilities).includes(QUESTIONS_CAPABILITY)
}

// ---- Card helpers ------------------------------------------------------------------

/// The conversation that holds the card (the companion's for escalations).
export const contextThread = (card: QuestionCard) => card.companion_thread_id || card.thread_id

export const belongsTo = (card: QuestionCard, workspace_id: string, thread_id: string) =>
  card.workspace_id === workspace_id && contextThread(card) === thread_id

/// A companion's open questions, on its own conversation (Android `companionQuestions`).
export const companionQuestions = (cards: readonly QuestionCard[], row: { id: string; thread_id: string }) =>
  cards.filter((card) => card.status === 'open' && card.companion_id === row.id && (!row.thread_id || contextThread(card) === row.thread_id))

export const offers = (card: QuestionCard, action: QuestionAction) => card.status === 'open' && card.actions.includes(action)

export const actionLabel = (action: QuestionAction, companion_name: string) =>
  action === 'snooze' ? 'Snooze' : action === 'dismiss' ? 'Dismiss' : `Let ${companion_name.trim() || 'your companion'} decide`

/// The status a successful reply must carry.
export const expectedStatus = (action?: QuestionAction): QuestionStatus =>
  action === 'snooze' ? 'snoozed' : action === 'dismiss' ? 'dismissed' : action === 'delegate' ? 'delegated' : 'resolved'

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

const UNSUPPORTED = new Set(['unknown_method', 'method_not_found', 'capability_unavailable'])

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
export const actionParams = (id: string, action: QuestionAction) => ({ id, answers: [], action })

/// Submits answers or a secondary action and returns the updated card. Throws
/// unless the daemon confirms this card with the expected status.
export async function sendQuestion(call: Call, card: QuestionCard, reply: { answers: QuestionAnswer[] } | { action: QuestionAction }): Promise<QuestionCard> {
  const action = 'action' in reply ? reply.action : undefined
  if (action && !offers(card, action)) throw new Error('This request no longer offers that action.')
  const response = await call('chat.question.answer', action ? actionParams(card.id, action) : answerParams(card.id, (reply as { answers: QuestionAnswer[] }).answers))
  if (response.error || response.ok === false) throw new Error(response.error?.message || 'Could not send. Your answers are saved here. Try again.')
  const result = parseQuestionCard(unwrapResult(response))
  if (!result || result.id !== card.id || result.status !== expectedStatus(action)) throw new Error('Could not confirm your answer. Check the conversation before trying again.')
  return result
}
