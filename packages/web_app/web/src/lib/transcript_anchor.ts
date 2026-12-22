/// Where inline notices sit in a transcript (Revision R8): a "Remembered" or
/// self-tool chip renders right after the item holding its tool call (the row,
/// or the collapsed group containing it). While a companion's turn runs, its
/// tool rows fold behind the compact live status row, and their chips render
/// with that row, so nothing trails at the bottom across later turns.

import type { Message } from './types'

/// Rows whose notices (Remembered, self-tool chips) render right after an
/// item: its own rows, and for the live status row the folded tool rows.
export function annotationTargets(
  item: { kind: 'row'; message: Message } | { kind: 'group'; items: Message[] } | { kind: 'extra' } | { kind: 'skills' },
  folded: Message[],
): Message[] {
  if (item.kind === 'row') return item.message.message_id.endsWith('-stream') ? folded : [item.message]
  if (item.kind === 'group') return item.items
  return []
}

/// The running turn's id prefix (`<turn>-`), from its streaming row.
export function liveTurnPrefix(rows: readonly Message[]): string | null {
  const stream = rows.findLast((row) => row.message_id.endsWith('-stream'))
  return stream ? stream.message_id.slice(0, -'stream'.length) : null
}

