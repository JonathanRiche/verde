/// Message reactions (Revision R8): chips under a message, a picker, and the
/// `chat.message.react` call. Pure helpers plus an injected-`call` RPC wrapper.

export const REACTION_EMOJI = ['👍', '❤️', '😂', '🎉', '👀', '✅', '🙏', '🔥'] as const

export interface Reactor {
  kind: 'user' | 'companion'
  companion_id?: string
  name?: string
}

export interface Reaction {
  emoji: string
  count: number
  /// The user reacted with this emoji.
  mine: boolean
  reactors: Reactor[]
}

export function parseReactions(raw: unknown): Reaction[] {
  if (!Array.isArray(raw)) return []
  const out: Reaction[] = []
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue
    const row = item as Record<string, unknown>
    const emoji = typeof row.emoji === 'string' ? row.emoji : ''
    if (!emoji) continue
    const reactors: Reactor[] = (Array.isArray(row.reactors) ? row.reactors : [])
      .filter((value): value is Record<string, unknown> => Boolean(value) && typeof value === 'object')
      .map((value) => ({
        kind: value.kind === 'companion' ? 'companion' as const : 'user' as const,
        ...(typeof value.companion_id === 'string' ? { companion_id: value.companion_id } : {}),
        ...(typeof value.name === 'string' ? { name: value.name } : {}),
      }))
    const count = typeof row.count === 'number' && row.count > 0 ? Math.floor(row.count) : Math.max(1, reactors.length)
    const mine = row.mine === true || reactors.some((reactor) => reactor.kind === 'user')
    if (out.some((existing) => existing.emoji === emoji)) continue
    out.push({ emoji, count, mine, reactors })
  }
  return out
}

/// The user adds (`on`) or removes their reaction. Idempotent: adding twice or
/// removing what isn't there changes nothing. Empty chips disappear.
export function toggleMine(list: readonly Reaction[], emoji: string, on: boolean): Reaction[] {
  const existing = list.find((row) => row.emoji === emoji)
  if (on) {
    if (existing?.mine) return [...list]
    if (existing) {
      return list.map((row) => (row.emoji === emoji
        ? { ...row, mine: true, count: row.count + 1, reactors: [...row.reactors, { kind: 'user' as const }] }
        : row))
    }
    return [...list, { emoji, count: 1, mine: true, reactors: [{ kind: 'user' }] }]
  }
  if (!existing?.mine) return [...list]
  return list
    .map((row) => (row.emoji === emoji
      ? { ...row, mine: false, count: row.count - 1, reactors: row.reactors.filter((reactor) => reactor.kind !== 'user') }
      : row))
    .filter((row) => row.count > 0)
}

/// A single emoji (one grapheme, pictographic), as the daemon validates.
export function isSingleEmoji(value: string): boolean {
  if (!value || value.length > 16) return false
  const Segmenter = (Intl as unknown as { Segmenter?: new (locale?: string, options?: { granularity: string }) => { segment(input: string): Iterable<unknown> } }).Segmenter
  const graphemes = Segmenter ? [...new Segmenter(undefined, { granularity: 'grapheme' }).segment(value)].length : [...value].length
  return graphemes === 1 && /\p{Extended_Pictographic}/u.test(value)
}

/// Chip tooltip: who reacted.
export function reactorsLabel(reaction: Reaction, nameOf: (companion_id: string) => string | undefined): string {
  const names = reaction.reactors.map((reactor) => (reactor.kind === 'user'
    ? 'You'
    : (reactor.companion_id && nameOf(reactor.companion_id)) || reactor.name || 'Companion'))
  return `${reaction.emoji} ${names.join(', ') || `${reaction.count}`}`
}

type Call = (method: string, params: unknown) => Promise<{ ok?: boolean; error?: { code?: string; message?: string } | null }>

export async function reactToMessage(
  call: Call,
  target: { workspace_id: string; thread_id: string; message_id: string },
  emoji: string,
  on: boolean,
): Promise<void> {
  const response = await call('chat.message.react', { ...target, emoji, on })
  if (response.error?.code === 'unknown_method' || response.error?.code === 'method_not_found') {
    throw new Error('Reactions need a newer Verde.')
  }
  if (response.error || response.ok === false) throw new Error(response.error?.message ?? 'Could not react')
}
