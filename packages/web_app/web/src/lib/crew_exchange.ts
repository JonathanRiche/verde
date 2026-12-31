/// Companion ↔ crew exchanges in a companion's own chat: rows the daemon marked
/// with `crew_exchange` (and a live turn it marked) fold into one line, so what
/// is left is said to the human. Only the daemon decides; nothing here reads
/// message wording.

import { supersededDelegations } from './delegation_event'
import type { Message } from './types'

export interface CrewExchange {
  /// The turn id.
  id: string
  /// The other chat's title or companion name; "" when unknown.
  name: string
  thread_id: string
}

/// A running turn the daemon reports as an exchange with another chat.
export interface LiveExchange {
  turn_id: string
  user_message_id: string
  exchange: CrewExchange
}

export interface ExchangeGroup {
  kind: 'exchange'
  id: string
  exchange: CrewExchange
  items: Message[]
  live: boolean
}

export function parseCrewExchange(raw: unknown): CrewExchange | null {
  if (!raw || typeof raw !== 'object') return null
  const row = raw as Record<string, unknown>
  if (typeof row.id !== 'string' || !row.id) return null
  return {
    id: row.id,
    name: typeof row.name === 'string' ? row.name : '',
    thread_id: typeof row.thread_id === 'string' ? row.thread_id : '',
  }
}

/// Tools the human acts on; same list as `foldsAsTool` in store_protocol.zig.
const HUMAN_TOOLS = new Set(['ask_user', 'record_decision', 'update_decision', 'resolve_decision', 'answer_question',
  'report_chat_blocked', 'propose_routine', 'approve_chat_turn'])

/// The tool a row's text names, without its server (`toolRowName` in
/// store_protocol.zig): "Tool:\nverde.ask_user", "MCP Tool ask_user", "mcp__verde__ask_user".
function toolRowName(text: string): string {
  let rest = text.trimStart()
  for (const label of ['Tool:', 'Input:']) if (rest.startsWith(label)) rest = rest.slice(label.length).trimStart()
  let name = rest.split('\n', 1)[0]!.trimEnd()
  if (name.startsWith('MCP Tool ')) name = name.slice('MCP Tool '.length)
  if (name.includes('__')) name = name.slice(name.lastIndexOf('__') + 2)
  return name.slice(name.lastIndexOf('.') + 1)
}

/// Live web rows carry the tool's title as their author, so both are read.
function foldsAsTool(message: Message): boolean {
  if (HUMAN_TOOLS.has(toolRowName(message.body)) || HUMAN_TOOLS.has(toolRowName(message.author ?? ''))) return false
  return Boolean(message.tool_call_kind) || message.author === 'Ran command' || message.author === 'Command failed'
}

/// Rows of the running turn that belong to the exchange: the prompt, the texts
/// and plain tool rows. Steers, notices, diffs and anything the human acts on
/// stay in the chat.
function inLiveExchange(message: Message, live: LiveExchange): boolean {
  if (message.message_id === live.user_message_id) return true
  if (!message.message_id.startsWith(`${live.turn_id}-`) && !message.message_id.startsWith(`turn:${live.turn_id}:`)) return false
  return message.role === 'assistant' || (message.role !== 'user' && foldsAsTool(message))
}

/// Replaces every exchange's rows with one group at its first row's place.
/// Everything else keeps its place and identity.
export function groupExchanges(messages: Message[], live: LiveExchange | null): Array<Message | ExchangeGroup> {
  const out: Array<Message | ExchangeGroup> = []
  const groups = new Map<string, ExchangeGroup>()
  // A decision handed over twice keeps only its newest line.
  const superseded = supersededDelegations(messages)
  for (const message of messages) {
    // The user's own handover to the companion is not part of crew chatter.
    if (message.system_event) {
      if (!superseded.has(message.message_id)) out.push(message)
      continue
    }
    const liveRow = !message.crew_exchange && live !== null && inLiveExchange(message, live)
    const exchange = message.crew_exchange ?? (liveRow ? live!.exchange : null)
    if (!exchange) {
      out.push(message)
      continue
    }
    let group = groups.get(exchange.id)
    if (!group) {
      group = { kind: 'exchange', id: exchange.id, exchange, items: [], live: false }
      groups.set(exchange.id, group)
      out.push(group)
    }
    group.items.push(message)
    group.live ||= liveRow
  }
  // A finished turn's stored rows arrive just before its live rows are dropped.
  for (const group of groups.values()) {
    if (!group.live || !group.items.some((row) => row.crew_exchange)) continue
    group.items = group.items.filter((row) => row.crew_exchange)
    group.live = false
  }
  return out
}

export const isExchangeGroup = (entry: Message | ExchangeGroup): entry is ExchangeGroup => 'kind' in entry && entry.kind === 'exchange'

/// The reply to the other chat. A running turn has none yet: its texts may
/// still turn out to be for the human.
const exchangeReply = (group: ExchangeGroup) => (group.live ? undefined : group.items.findLast((row) => row.role === 'assistant'))

export function exchangeLabel(group: ExchangeGroup, companion: string): string {
  const other = group.exchange.name || 'another chat'
  return exchangeReply(group) ? `${companion} → ${other}` : `${other} → ${companion}`
}

/// Who an agent's message in the opened exchange is from. The daemon names the
/// chat there and not in the author, which may be older or only what the sender
/// claimed.
export const exchangeAgentName = (group: ExchangeGroup): string => (group.exchange.name ? `Agent · ${group.exchange.name}` : 'Agent')

export function exchangeTime(group: ExchangeGroup): number | null {
  return exchangeReply(group)?.created_at_ms ?? group.items.find((row) => row.role === 'user')?.created_at_ms ??
    group.items.find((row) => row.created_at_ms && !row.message_id.endsWith('-stream'))?.created_at_ms ?? null
}
