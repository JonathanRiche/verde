import type { Message } from './types'

/**
 * The transcript cards the user opened or closed, for as long as the page is
 * loaded. A card not in here shows collapsed, a failed tool call included (its
 * header shows the failure). Keys carry the chat: message ids can repeat
 * between chats.
 */
const cards = new Map<string, boolean>()

export interface CardChat { workspace_id: string; thread_id?: string }

export function cardKey(chat: CardChat, part: string, id: string): string {
  return JSON.stringify([chat.workspace_id, chat.thread_id ?? '', part, id])
}

export function cardOpen(key: string): boolean {
  return cards.get(key) ?? false
}

export function setCardOpen(key: string, open: boolean): void {
  cards.set(key, open)
}

/// A row's lasting identity. A tool call's row is `<turn>-tool-<call>` while it
/// runs and `turn:<turn>:msg:<n>` once saved; the turn and call id name it in
/// both. A call id alone can repeat in later turns.
export function cardRowId(message: Message): string {
  const id = message.message_id
  const call = message.tool_call_id
  if (!call) return id
  const live = `-tool-${call}`
  const turn = id.endsWith(live) ? id.slice(0, -live.length) : id.match(/^turn:(.+):msg:\d+$/)?.[1]
  return turn ? `${turn}|${call}` : id
}

/// The key a group's state is held under: whichever member the user toggled it
/// under, else its first row. Earlier pages can change which row is first.
export function groupCardKey(chat: CardChat, kind: 'tool' | 'subagent', items: Message[]): string {
  const keys = items.map((message) => cardKey(chat, `group:${kind}`, cardRowId(message)))
  return keys.find((key) => cards.has(key)) ?? keys[0] ?? cardKey(chat, `group:${kind}`, '')
}
