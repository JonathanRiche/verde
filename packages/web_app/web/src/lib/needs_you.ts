/// The one "Needs you" model behind the button's badge, the inbox and the cue
/// for a new question. Pure: `needs_state.ts` feeds it what each machine said.
///
/// A host is this machine or a paired one. Everything a host lists is keyed by
/// its runtime ID, because IDs repeat across machines.

import type { NeedsCard } from './companion_r2'
import { cardKey, type QuestionCard } from './questions'

/// `loading` until the first answer; a failed read later keeps what it had.
export type ListState = 'loading' | 'ok' | 'unsupported'

export interface NeedsHost {
  /// "" for this machine until its ID is known.
  runtime_id: string
  label: string
  remote: boolean
  /// `stale`: the last read failed. `offline`: there is no connection.
  status: 'ok' | 'stale' | 'offline'
  questions: ListState
  question_cards: readonly QuestionCard[]
  needs: ListState
  needs_cards: readonly NeedsCard[]
  /// The companions' own counts, for before the lists arrive.
  companions: ReadonlyArray<{ needs_you: number; questions_open: number }>
  /// Approvals the client sees live. `owned` ones are in `needs_you` too.
  approvals?: ReadonlyArray<{ card: NeedsCard; owned: boolean }>
}

interface Origin {
  key: string
  runtime_id: string
  /// "" for this machine.
  host_label: string
  stale: boolean
}
export type NeedsItem = Origin & { card: NeedsCard }
export type QuestionItem = Origin & { card: QuestionCard }

export interface NeedsInbox {
  /// Tool approvals, then requests about a companion; each oldest first.
  approvals: NeedsItem[]
  /// Prose decisions of a daemon without structured questions.
  decisions: NeedsItem[]
  /// Oldest first.
  questions: QuestionItem[]
  /// Machines too old to answer from here: only how much waits on them.
  on_host: Array<{ runtime_id: string; host_label: string; count: number; stale: boolean }>
  /// Machines whose list may be out of date or missing.
  unreachable: Array<{ runtime_id: string; host_label: string; status: 'stale' | 'offline'; remote: boolean }>
  total: number
}

const count = (rows: NeedsHost['companions']) =>
  rows.reduce((sum, row) => sum + Math.max(0, row.needs_you) + Math.max(0, row.questions_open), 0)

/// Unknown ages go last: they must not push a dated card down.
const oldestFirst = (a: { created_at_ms: number }, b: { created_at_ms: number }) =>
  (a.created_at_ms || Infinity) === (b.created_at_ms || Infinity) ? 0 : (a.created_at_ms || Infinity) - (b.created_at_ms || Infinity)

const sameRequest = (a: NeedsCard, b: NeedsCard) => Boolean(a.turn_id && a.call_id && a.turn_id === b.turn_id && a.call_id === b.call_id)
const sameChat = (a: NeedsCard, b: NeedsCard) => Boolean(a.thread_id) && a.thread_id === b.thread_id && a.workspace_id === b.workspace_id

/// One entry per machine: two saved connections can reach the same one, and a
/// connection can lead back to this machine, which already lists its own.
export function distinctHosts(hosts: readonly NeedsHost[]): NeedsHost[] {
  const out: NeedsHost[] = []
  for (const host of [...hosts].sort((a, b) => Number(a.remote) - Number(b.remote))) {
    const at = host.runtime_id ? out.findIndex((row) => row.runtime_id === host.runtime_id) : -1
    if (at < 0) out.push(host)
    else if (out[at]!.remote && out[at]!.status !== 'ok' && host.status === 'ok') out[at] = host
  }
  return out
}

export function mergeNeeds(hosts: readonly NeedsHost[]): NeedsInbox {
  const inbox: NeedsInbox = { approvals: [], decisions: [], questions: [], on_host: [], unreachable: [], total: 0 }
  const seen: NeedsItem[] = []
  for (const host of distinctHosts(hosts)) {
    const origin = { runtime_id: host.remote ? host.runtime_id : '', host_label: host.remote ? host.label : '', stale: host.status !== 'ok' }
    if (host.status !== 'ok') inbox.unreachable.push({ runtime_id: origin.runtime_id, host_label: origin.host_label, status: host.status, remote: host.remote })
    // An old machine cannot be answered from here, so its own count stands.
    if (host.remote && host.questions === 'unsupported') {
      const waiting = count(host.companions)
      if (waiting > 0) inbox.on_host.push({ runtime_id: host.runtime_id, host_label: host.label, count: waiting, stale: origin.stale })
      inbox.total += waiting
      continue
    }
    const key = (id: string) => `${origin.runtime_id}\u0000${id}`
    const questions = new Map<string, QuestionItem>()
    for (const card of host.question_cards) {
      if (card.status === 'open' && !questions.has(card.id)) questions.set(card.id, { ...origin, key: cardKey(card), card })
    }
    inbox.questions.push(...questions.values())

    const approvals: NeedsItem[] = []
    const decisions = new Map<string, NeedsItem>()
    for (const card of host.needs_cards) {
      const item = { ...origin, key: key(card.key), card }
      // The question list already holds every open decision.
      if (card.kind === 'decision') { if (host.questions === 'unsupported') decisions.set(card.key, item) }
      else if (!seen.some((row) => row.key === item.key || sameRequest(row.card, card))) { approvals.push(item); seen.push(item) }
    }
    let unowned = 0
    for (const { card, owned } of host.approvals ?? []) {
      if (seen.some((row) => sameRequest(row.card, card)) || approvals.some((row) => row.card.kind === 'approval' && sameChat(row.card, card))) continue
      const item = { ...origin, key: key(card.key), card }
      approvals.push(item)
      seen.push(item)
      if (!owned) unowned += 1
    }
    inbox.approvals.push(...approvals)
    inbox.decisions.push(...decisions.values())
    inbox.total += host.questions !== 'loading' && host.needs !== 'loading'
      ? approvals.length + decisions.size + questions.size
      : count(host.companions) + unowned
  }
  const tool = (item: NeedsItem) => Number(item.card.kind !== 'approval')
  inbox.approvals.sort((a, b) => tool(a) - tool(b) || oldestFirst(a.card, b.card))
  inbox.decisions.sort((a, b) => oldestFirst(a.card, b.card))
  inbox.questions.sort((a, b) => oldestFirst(a.card, b.card))
  return inbox
}

/// What needs the user, everywhere. Lists that hold different things add up;
/// taking the larger of two counts would hide one of them.
export const needsCount = (hosts: readonly NeedsHost[]): number => mergeNeeds(hosts).total

export const countBadge = (total: number) => (total > 99 ? '99+' : String(total))
export const needsLabel = (total: number) => (total > 0 ? `Needs you, ${total} waiting` : 'Needs you, nothing waiting')

// ---- Cue for a new question -----------------------------------------------------

/// Which machines' lists were read before, and every question seen on them.
/// Kept across reconnects: a card is announced once, or never.
export interface CueState { primed: ReadonlySet<string>; seen: ReadonlySet<string> }
export const EMPTY_CUE: CueState = { primed: new Set(), seen: new Set() }

export interface Cue { cards: QuestionCard[]; text: string }

export function cueText(cards: readonly QuestionCard[]): string {
  if (cards.length !== 1) return `${cards.length} new questions need you`
  const card = cards[0]!
  return `${card.companion_name.trim() || card.source?.title || 'A chat'} asks: ${card.title || card.ask || 'a question for you'}`
}

/// The questions to announce after a change. The first list from a machine is
/// what was already there; later ones may hold something new. A card that stays
/// silent (quiet, notifications off, already on screen) counts as seen.
export function freshCue(
  state: CueState,
  hosts: readonly NeedsHost[],
  options: { enabled: boolean; onScreen: (card: QuestionCard) => boolean },
): { state: CueState; cue: Cue | null } {
  const primed = new Set(state.primed)
  const seen = new Set(state.seen)
  const cards: QuestionCard[] = []
  for (const host of distinctHosts(hosts)) {
    if (host.questions !== 'ok' || host.status !== 'ok') continue
    const id = host.remote ? host.runtime_id : ''
    const first = !primed.has(id)
    primed.add(id)
    for (const card of host.question_cards) {
      const key = `${id}\u0000${card.id}`
      if (card.status !== 'open' || seen.has(key)) continue
      seen.add(key)
      if (!first && !card.quiet && options.enabled && !options.onScreen(card)) cards.push(card)
    }
  }
  if (primed.size === state.primed.size && seen.size === state.seen.size) return { state, cue: null }
  return { state: { primed, seen }, cue: cards.length > 0 ? { cards, text: cueText(cards) } : null }
}
