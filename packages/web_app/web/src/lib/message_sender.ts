/// Who sent a transcript row (Revision R6) and steer unwrapping.
///
/// Rows a companion sent carry `sender: {kind:"companion", companion_id, name}`;
/// rows a scheduled routine started carry
/// `sender: {kind:"routine", schedule_id, name}` (name "" once the schedule is
/// deleted); everything else is the human ("You"). Steers arrive fenced for the provider
/// (`<verde_parent_message from_thread="…">…</verde_parent_message>` plus a
/// "(Steering from …)" or delegation trailer); the UI only ever shows the
/// inner words.

import { withDelegationEvent } from './delegation_event'
import type { Message } from './types'

export interface CompanionSender {
  kind: 'companion'
  companion_id: string
  name: string
}

export interface RoutineSender {
  kind: 'routine'
  schedule_id: string
  /// The schedule's current name; "" when the schedule was deleted.
  name: string
}

export type MessageSender = CompanionSender | RoutineSender

export function parseSender(raw: unknown): MessageSender | null {
  if (!raw || typeof raw !== 'object') return null
  const row = raw as Record<string, unknown>
  if (row.kind === 'routine') {
    return {
      kind: 'routine',
      schedule_id: typeof row.schedule_id === 'string' ? row.schedule_id : '',
      name: typeof row.name === 'string' ? row.name : '',
    }
  }
  if (row.kind !== 'companion') return null
  const companion_id = typeof row.companion_id === 'string' ? row.companion_id : ''
  const name = typeof row.name === 'string' ? row.name : ''
  if (!companion_id && !name) return null
  return { kind: 'companion', companion_id, name }
}

const STEER_OPEN = '<verde_parent_message from_thread="'
const STEER_CLOSE = '\n</verde_parent_message>'

/// A fenced steer: its inner words (escaped closers restored) and the source
/// thread named by the wrapper. Null when the body is not a fenced steer.
export function parentSteer(body: string): { text: string; from_thread: string } | null {
  if (!body.startsWith(STEER_OPEN)) return null
  const headerEnd = body.indexOf('">\n', STEER_OPEN.length)
  if (headerEnd < 0) return null
  const from_thread = body.slice(STEER_OPEN.length, headerEnd)
  const start = headerEnd + 3
  const end = body.lastIndexOf(STEER_CLOSE)
  if (end < 0) return null
  const text = end < start ? '' : body.slice(start, end).replaceAll('<\\/verde_parent_message>', '</verde_parent_message>')
  return { text, from_thread }
}

/// The words inside a fenced steer, whatever the row's role; null otherwise.
export const parentSteerBody = (body: string): string | null => parentSteer(body)?.text ?? null

/// A steer row id (`turn:<t>:steer:<id>` stored, `<turn>-steer-<id>` live).
export const isSteerId = (message_id: string | undefined) => Boolean(message_id && /(^|[:-])steer[:-]/.test(message_id))

const SCHEDULE_OPEN = '<verde_schedule'
const SCHEDULE_CLOSE = '</verde_schedule>'

/// The prompt of a routine run: the text after the scheduler's leading
/// `<verde_schedule …>…</verde_schedule>` envelope, leading whitespace
/// trimmed. Call only for rows the daemon labeled `sender.kind === "routine"`;
/// a body without the envelope is returned as is.
export function routinePrompt(body: string): string {
  if (!body.startsWith(SCHEDULE_OPEN)) return body
  const end = body.indexOf(SCHEDULE_CLOSE)
  if (end < 0) return body
  return body.slice(end + SCHEDULE_CLOSE.length).trimStart()
}

/// "Routine · <name>", or just "Routine" once the schedule was deleted.
export const routineLabel = (name: string) => (name ? `Routine · ${name}` : 'Routine')

/// How a row is attributed. Fenced steers always come from an agent: the
/// sending companion (by `sender`, else the wrapper's `from_thread` when it is
/// a known companion thread), otherwise a generic "Agent". Only unfenced rows
/// are the human's ("You", "steered" for an unfenced steer). A routine row
/// (trusted daemon `sender`, never inferred from text) shows its prompt with
/// the scheduler envelope stripped.
export interface RowAttribution {
  who: 'you' | 'companion' | 'agent' | 'routine' | 'other'
  companion_id: string
  name: string
  steered: boolean
  body: string
}

/// The daemon writes "Agent" or "Agent · <chat title>" on prompts an agent sent.
const isAgentAuthor = (author: unknown): author is string => typeof author === 'string' && (author === 'Agent' || author.startsWith('Agent · '))

export interface Roster {
  nameOf: (companion_id: string) => string | undefined
  byThread: (thread_id: string) => { id: string; name: string } | undefined
}

export function attributeRow(
  message: { message_id?: string; role: string; author?: string; body: string; sender?: MessageSender | null },
  roster: Roster,
): RowAttribution {
  const fenced = parentSteer(message.body)
  const body = fenced ? fenced.text : message.body
  const sender = message.sender
  if (sender?.kind === 'routine') {
    return { who: 'routine', companion_id: '', name: sender.name, steered: Boolean(fenced) || isSteerId(message.message_id), body: routinePrompt(body) }
  }
  if (sender?.kind === 'companion') {
    const name = (sender.companion_id && roster.nameOf(sender.companion_id)) || sender.name || 'Companion'
    return { who: 'companion', companion_id: sender.companion_id, name, steered: Boolean(fenced) || isSteerId(message.message_id), body }
  }
  if (fenced) {
    const owner = fenced.from_thread ? roster.byThread(fenced.from_thread) : undefined
    return owner
      ? { who: 'companion', companion_id: owner.id, name: owner.name, steered: true, body }
      : { who: 'agent', companion_id: '', name: 'Agent', steered: true, body }
  }
  if (message.role === 'user' && isAgentAuthor(message.author)) {
    return { who: 'agent', companion_id: '', name: message.author!, steered: isSteerId(message.message_id), body }
  }
  if (message.role === 'user') {
    return { who: 'you', companion_id: '', name: 'You', steered: isSteerId(message.message_id), body }
  }
  return { who: 'other', companion_id: '', name: '', steered: false, body }
}

/// The live user row a `chat.turn.tail` result announces for a turn another
/// sender started (a companion or a scheduled routine): `user_prompt` keyed
/// by `user_message_id`, attributed by `user_sender`, else by an agent's
/// `user_author`. Human turns return null
/// because the sending client already shows its own optimistic row. Live rows
/// carry no timestamp.
export function tailUserRow(
  result: { user_message_id?: unknown; user_prompt?: unknown; user_sender?: unknown; user_author?: unknown; system_event?: unknown } | null | undefined,
  turn_id: string,
): Message | null {
  if (!result) return null
  // A delegation's prompt is Verde's: new daemons mark it and send no text.
  const prompt = typeof result.user_prompt === 'string' ? result.user_prompt : ''
  const stored_id = typeof result.user_message_id === 'string' && result.user_message_id ? result.user_message_id : `turn:${turn_id}:user`
  const delegated = withDelegationEvent<Message>({ message_id: stored_id, role: 'user', author: '', body: prompt }, result.system_event)
  if (delegated.system_event) return delegated
  if (typeof result.user_prompt !== 'string') return null
  const sender = parseSender(result.user_sender)
  if (!sender && !isAgentAuthor(result.user_author)) return null
  const message_id = typeof result.user_message_id === 'string' && result.user_message_id ? result.user_message_id : `${turn_id}-user`
  if (!sender) return { message_id, role: 'user', author: result.user_author as string, body: result.user_prompt }
  const author = sender.kind === 'routine' ? routineLabel(sender.name) : sender.name || 'Companion'
  return { message_id, role: 'user', author, body: result.user_prompt, sender }
}
