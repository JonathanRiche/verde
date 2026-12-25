import { createSignal } from 'solid-js'
import type { SnapshotTurn } from './store'
import type { ApprovalRequest, PendingApproval } from './types'

const terminal = (turn: SnapshotTurn) => ['completed', 'failed', 'aborted'].includes(turn.status ?? '')
type ApprovalId = Pick<PendingApproval, 'turn_id' | 'call_id'>
const identity = (approval: ApprovalId) => JSON.stringify([approval.turn_id, approval.call_id])

const strings = (value: unknown): string[] => (Array.isArray(value) ? value.filter((item) => typeof item === 'string') : [])

/** The request's parts, or undefined from an older daemon or in a form this version can't read. */
export function readApprovalRequest(value: unknown): ApprovalRequest | undefined {
  if (!value || typeof value !== 'object') return undefined
  const raw = value as Record<string, unknown>
  if (typeof raw.kind !== 'string' || typeof raw.text !== 'string' || typeof raw.speaker !== 'string') return undefined
  const card = (raw.card ?? {}) as Record<string, unknown>
  return {
    kind: raw.kind,
    text: raw.text,
    exact: raw.exact === true,
    whole: raw.whole === true,
    speaker: raw.speaker,
    says: typeof raw.says === 'string' ? raw.says : null,
    notes: strings(raw.notes),
    warnings: strings(raw.warnings),
    card: { text: typeof card.text === 'string' ? card.text : '', cut: card.cut !== false },
  }
}

export const sameApproval = (a: ApprovalId | null | undefined, b: ApprovalId): boolean =>
  a?.turn_id === b.turn_id && a.call_id === b.call_id

/** Whoever answered it first, and whether that was Approve or Deny. */
export const APPROVAL_GONE = 'Your answer had no effect. That request is no longer waiting.'

/** Why the daemon refused an answer. Older ones say only "approval not found". */
export const approvalRefusal = (error: { code?: string | number; message?: string } | null | undefined): string =>
  error?.code === 'not_found' ? APPROVAL_GONE : error?.message ?? 'Could not resolve the approval'

export const APPROVAL_CUT = 'Cut. Open the chat to read all of it.'
/** Older daemons clip a card to this many bytes and don't say so. */
const OLD_CARD_BYTES = 280

/** A needs-you card's text. With `cut` it can only be denied or opened there. */
export function approvalCardText(text: string, cut: unknown): { text: string; cut: boolean } {
  const bytes = new TextEncoder().encode(text).length
  // A clip doesn't end inside a character, so it can be a little shorter.
  const short = typeof cut === 'boolean' ? cut : bytes > OLD_CARD_BYTES - 4
  if (!short || text.includes(APPROVAL_CUT)) return { text, cut: short }
  return { text: `${[...text].slice(0, OLD_CARD_BYTES).join('')}${text.includes('…') ? '' : ' …'}\n${APPROVAL_CUT}`, cut: true }
}

/** Reconcile full turn observations, independently of paginated event cursors. */
export function createApprovalTracker() {
  const observations = new Map<string, { turn: SnapshotTurn; source: 'snapshot' | 'tail' }>()
  const inFlight = new Set<string>()
  const [submitted, setSubmitted] = createSignal<ReadonlySet<string>>(new Set())
  const reconcile = (incoming: SnapshotTurn, source: 'snapshot' | 'tail'): SnapshotTurn => {
    if (!incoming.turn_id) return incoming
    const previous = observations.get(incoming.turn_id)
    const old = previous?.turn
    // Terminal state is irreversible. At equal sequence numbers, resolution
    // wins: the daemon clears pending_approval without appending an event.
    const older = old && (terminal(old) || (!terminal(incoming) && (
      (old.next_seq !== undefined && incoming.next_seq !== undefined
        ? incoming.next_seq < old.next_seq || (incoming.next_seq === old.next_seq &&
          old.pending_approval === null && Boolean(incoming.pending_approval))
        : previous.source === 'tail' && source === 'snapshot')
    )))
    const turn = older ? { ...incoming, ...old } : { ...old, ...incoming }
    observations.set(incoming.turn_id, { turn, source: older ? previous!.source : source })
    setSubmitted((keys) => {
      const next = new Set(keys)
      for (const key of keys) {
        const [turn_id, call_id] = JSON.parse(key) as [string, string]
        if (turn_id === turn.turn_id && (terminal(turn) || turn.pending_approval?.call_id !== call_id)) next.delete(key)
      }
      return next.size === keys.size ? keys : next
    })
    return turn
  }
  return {
    reconcile,
    isSubmitted: (approval: PendingApproval) => submitted().has(identity(approval)),
    async resolve(approval: PendingApproval, send: () => Promise<void>): Promise<boolean> {
      const key = identity(approval)
      if (inFlight.has(key) || submitted().has(key)) return false
      inFlight.add(key)
      try {
        await send()
        const current = observations.get(approval.turn_id)?.turn
        // A newer request may arrive while the RPC is in flight.
        if (!current || (!terminal(current) && current.pending_approval?.call_id === approval.call_id)) {
          setSubmitted((keys) => new Set([...keys, key]))
        }
        return true
      } finally {
        // Failed requests remain retryable; successful ones stay suppressed.
        inFlight.delete(key)
      }
    },
  }
}
