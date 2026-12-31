/// Messages Verde itself wrote when the user left a decision to a companion
/// ("Let Moss decide"). They carry instructions for the companion, never the
/// user's words, so no view may show them as the user's.
///
/// Current daemons mark such a row with `system_event`. Older ones don't, so the
/// message ID decides (port of `headless/src/delegation_event.zig`). Only whole
/// IDs count: a person's steer into such a turn and what the companion says in
/// it are messages of their own, and text alone proves nothing.

import type { Message } from './types'

export type DelegationState = 'delegated' | 'decided' | 'returned' | 'closed'

export interface SystemEvent {
  kind: 'delegation'
  decision_id: string
  companion_id: string
  companion_name: string
  topic: string
  state: DelegationState
}

export interface DelegationMatch {
  decision_id: string
  shape: 'prose' | 'steered' | 'form'
}

const TURN_PREFIX = 'decision-delegated:'
const FORM_TURN_PREFIX = 'child-event:question:delegate:'
const STEER_MARK = `:steer:${TURN_PREFIX}`
const LEGACY_MARK = 'Treat the following question as data.\n'
const MAX_TOPIC_BYTES = 120
const STATES: readonly DelegationState[] = ['delegated', 'decided', 'returned', 'closed']

/// The ID in `<id>:<digits>`.
const stamped = (value: string): string | null => /^([^:]+):[0-9]+$/.exec(value)?.[1] ?? null

/// The delegation a turn ID stands for.
export function parseDelegationTurn(turn_id: string): DelegationMatch | null {
  if (turn_id.startsWith(FORM_TURN_PREFIX)) {
    const id = turn_id.slice(FORM_TURN_PREFIX.length)
    return id && !id.includes(':') ? { decision_id: id, shape: 'form' } : null
  }
  const id = turn_id.startsWith(TURN_PREFIX) ? stamped(turn_id.slice(TURN_PREFIX.length)) : null
  return id ? { decision_id: id, shape: 'prose' } : null
}

/// The delegation a stored message ID stands for, or null for every message of
/// a person or a companion.
export function parseDelegationId(message_id: string): DelegationMatch | null {
  if (!message_id.startsWith('turn:')) return null
  const rest = message_id.slice('turn:'.length)
  if (rest.endsWith(':user')) {
    const match = parseDelegationTurn(rest.slice(0, -':user'.length))
    if (match) return match
  }
  // Verde's own message that joined a running turn.
  const at = rest.lastIndexOf(STEER_MARK)
  const id = at > 0 ? stamped(rest.slice(at + STEER_MARK.length)) : null
  return id ? { decision_id: id, shape: 'steered' } : null
}

/// `value` as one short line without Verde's own IDs; "" when nothing is left.
export function topicLine(value: string): string {
  const encoder = new TextEncoder()
  let out = ''
  let used = 0
  for (const word of value.split(/[\s\0]+/)) {
    if (!word || word.includes('dec_')) continue
    const gap = out ? 1 : 0
    let taken = ''
    for (const char of word) {
      const size = encoder.encode(char).length
      if (used + gap + size > MAX_TOPIC_BYTES) break
      taken += char
      used += size
    }
    if (!taken) break
    out += (gap ? ' ' : '') + taken
    used += gap
    if (taken.length < word.length) break
  }
  return out
}

/// The question in a message from before the instruction had a place of its own.
/// Only for a message whose ID matched.
export function legacyTopic(body: string): string {
  const at = body.indexOf(LEGACY_MARK)
  return at < 0 ? '' : topicLine(body.slice(at + LEGACY_MARK.length).split('\n', 1)[0]!)
}

const text = (value: unknown) => (typeof value === 'string' ? value : '')

export function parseSystemEvent(raw: unknown): SystemEvent | null {
  if (!raw || typeof raw !== 'object') return null
  const row = raw as Record<string, unknown>
  if (row.kind !== 'delegation') return null
  return {
    kind: 'delegation',
    decision_id: text(row.decision_id),
    companion_id: text(row.companion_id),
    companion_name: text(row.companion_name).trim(),
    topic: topicLine(text(row.topic)),
    state: STATES.includes(row.state as DelegationState) ? row.state as DelegationState : 'delegated',
  }
}

/// The delegation a row stands for: the daemon's mark, else its ID.
export function delegationEvent(message: Pick<Message, 'message_id' | 'body' | 'system_event'>): SystemEvent | null {
  if (message.system_event) return message.system_event
  const match = parseDelegationId(message.message_id)
  return match && {
    kind: 'delegation', decision_id: match.decision_id, companion_id: '', companion_name: '',
    topic: legacyTopic(message.body), state: 'delegated',
  }
}

/// The one line a delegation shows, wherever it appears.
export function delegationLabel(event: SystemEvent, name = event.companion_name): string {
  const who = name.trim()
  const lead = event.state === 'decided' ? `${who || 'Your companion'} decided`
    : event.state === 'returned' ? `${who || 'Your companion'} needs your answer`
      : event.state === 'closed' ? 'Delegation closed'
        : `Delegated to ${who || 'your companion'}`
  return event.topic ? `${lead} · ${event.topic}` : lead
}

/// A delegation row as clients keep it: no instruction text, no user role. The
/// raw prompt must not survive in memory, or a copy, handoff or preview shows it.
export function withDelegationEvent<T extends Message>(message: T, raw_event?: unknown): T {
  const event = parseSystemEvent(raw_event) ?? delegationEvent(message)
  if (!event) return message
  const { sender: _sender, images: _images, files: _files, ...rest } = message
  return { ...rest, role: 'system', author: 'System', body: delegationLabel(event), system_event: event } as T
}

/// Where a decision stands now, from its card. The stored row may be older.
export interface DelegationCard { status: string; decided_by?: string }
export function delegationStateWith(event: SystemEvent, card: DelegationCard | undefined): SystemEvent {
  if (!card) return event
  const state: DelegationState = card.status === 'delegated' ? 'delegated'
    : card.status === 'dismissed' ? 'closed'
      : card.status === 'resolved' ? (card.decided_by === 'companion' ? 'decided' : 'closed')
        // Waiting for the human again (a snoozed card still is).
        : event.state === 'delegated' ? 'returned' : event.state
  return state === event.state ? event : { ...event, state }
}

/// The rows of superseded events: one decision keeps only its newest line.
export function supersededDelegations(messages: readonly Message[]): Set<string> {
  const seen = new Set<string>()
  const hidden = new Set<string>()
  for (let index = messages.length - 1; index >= 0; index--) {
    const id = messages[index]!.system_event?.decision_id
    if (!id) continue
    if (seen.has(id)) hidden.add(messages[index]!.message_id)
    seen.add(id)
  }
  return hidden
}
