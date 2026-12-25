import type { LivePane, RpcEnvelope } from './types'

/// The chat's own composer, or a box outside it (companion panel, line prompt).
export type SendBox = 'composer' | 'panel'

interface SendAttempt {
  id: string
  /// What was in the box at send, to tell a retry from a new message.
  content: string
}

export const SEND_ATTEMPTS_KEY = 'verde.web.send_attempts.v1'

/// The daemon keeps each finished turn id for good, so this answer to a repeated
/// start means the first one arrived. (It says so only in the message text.)
export function turnAlreadyTaken(response: RpcEnvelope): boolean {
  return response.error?.code === 'invalid_state' && response.error.message.includes('already consumed')
}

/// Ids of messages without a confirmed answer. A lost answer leaves the text in
/// the box; sending it again must reuse the id, because the daemon runs each id
/// once. A box holds one message, so there is one attempt per chat and box.
export function createSendAttempts(storage?: Pick<Storage, 'getItem' | 'setItem'>) {
  const attempts = new Map<string, SendAttempt>()
  const keyOf = (pane: LivePane, box: SendBox) => JSON.stringify([pane.workspace_id, pane.thread_id, box])
  try {
    for (const [key, value] of Object.entries(JSON.parse(storage?.getItem(SEND_ATTEMPTS_KEY) ?? '{}') as Record<string, SendAttempt>)) {
      if (typeof value?.id === 'string' && typeof value.content === 'string') attempts.set(key, value)
    }
  } catch { /* Unreadable or unavailable storage only costs retries across a reload. */ }
  // Only the composer's text survives a reload, so only its attempts do.
  const saved = new Set(attempts.keys())
  const persist = () => {
    try {
      storage?.setItem(SEND_ATTEMPTS_KEY, JSON.stringify(Object.fromEntries([...saved].map((key) => [key, attempts.get(key)]))))
    } catch { /* As above. */ }
  }
  const forget = (pane: LivePane, box: SendBox) => {
    const key = keyOf(pane, box)
    attempts.delete(key)
    if (saved.delete(key)) persist()
  }
  return {
    isRetry: (pane: LivePane, box: SendBox, content: string) => attempts.get(keyOf(pane, box))?.content === content,
    /// The id to send `content` with: the unconfirmed one for the same content.
    idFor: (pane: LivePane, box: SendBox, content: string, mint: () => string): string => {
      const known = attempts.get(keyOf(pane, box))
      if (known?.content === content) return known.id
      forget(pane, box)
      const id = mint()
      attempts.set(keyOf(pane, box), { id, content })
      return id
    },
    /// The send failed or got no answer, and its text is back in the box.
    unconfirmed: (pane: LivePane, box: SendBox) => {
      const key = keyOf(pane, box)
      if (box !== 'composer' || !attempts.has(key)) return
      saved.add(key)
      persist()
    },
    /// Accepted, or the box was emptied: the same words written later are a new message.
    forget,
  }
}
