/// What waits for the user on paired machines, read over their saved
/// connections (`/api/chat-connection-rpc`). Every card keeps the runtime it
/// came from, so an answer goes back to that machine and no other.

import { parseCompanionList } from './companion'
import { fetchNeeds, isUnknownMethod, type NeedsCard } from './companion_r2'
import type { ChatConnection } from './connections'
import type { ListState, NeedsHost } from './needs_you'
import { keepCards, listQuestions, type QuestionCard } from './questions'
import type { RpcEnvelope } from './types'

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>
type HostRpc = (connection: ChatConnection, runtime_id: string, method: string, params: unknown) => Promise<RpcEnvelope>

const NOT_SERVED = new Set(['forbidden', 'insufficient_scope', 'capability_unavailable', 'UnsupportedRemoteMethod'])

/// A read the other side cannot serve is "not supported", whichever way an
/// older gateway or a limited session says so (one names no code at all).
export const optionalRead = (call: Call): Call => async (method, params) => {
  const response = await call(method, params)
  const reason = response.error?.code || response.error?.message || ''
  return NOT_SERVED.has(reason) ? { ...response, ok: false, error: { code: 'unknown_method', message: reason } } : response
}

export interface HostRead {
  questions: ListState
  question_cards: QuestionCard[]
  needs: ListState
  needs_cards: NeedsCard[]
  companions: Array<{ needs_you: number; questions_open: number }>
}

/// One machine's lists, or null when any read failed: half a list would make
/// cards vanish that are still open.
export async function readHost(call: Call): Promise<HostRead | null> {
  const read = optionalRead(call)
  try {
    const listed = await read('companion.list', {})
    const companions = parseCompanionList(listed)?.companions ?? []
    if (listed.error && !isUnknownMethod(listed)) return null
    const counts = companions.map(({ needs_you, questions_open }) => ({ needs_you, questions_open }))
    const questions = await listQuestions(read)
    if (questions.status === 'error') return null
    // Without questions nothing there is answerable from here; its count is enough.
    if (questions.status === 'unsupported') {
      return { questions: 'unsupported', question_cards: [], needs: 'unsupported', needs_cards: [], companions: counts }
    }
    const needs = await fetchNeeds(read)
    if (needs.status === 'error') return null
    return {
      questions: 'ok', question_cards: questions.cards.filter((card) => card.status === 'open'),
      needs: needs.status, needs_cards: needs.status === 'ok' ? needs.value : [], companions: counts,
    }
  } catch {
    return null
  }
}

interface Entry { connection: ChatConnection; host: NeedsHost; reading: Promise<void> | null; again: boolean; generation: number }

/// Keeps one `NeedsHost` per paired machine. `changed` runs after every update.
export function createRemoteHosts(rpc: HostRpc, changed: () => void) {
  const entries = new Map<string, Entry>()
  // Remember the last known runtime_id for each profile_id: the gateway sends
  // `runtime_id: null` while a paired host is disconnected, and we keep its
  // cards marked offline/stale until the profile itself is removed.
  const profileRuntime = new Map<string, string>()
  const usable = (connection: ChatConnection) => connection.ready && Boolean(connection.runtime_id)

  const read = (runtime_id: string): Promise<void> => {
    const entry = entries.get(runtime_id)
    if (!entry || !usable(entry.connection)) return Promise.resolve()
    if (entry.reading) {
      entry.again = true
      return entry.reading
    }
    const generation = entry.generation
    entry.reading = readHost((method, params) => rpc(entry.connection, runtime_id, method, params)).then((result) => {
      if (entries.get(runtime_id) !== entry) return
      // A list taken before an answer landed would bring the card back.
      if (entry.generation !== generation) entry.again = true
      else if (!result) entry.host = { ...entry.host, status: usable(entry.connection) ? 'stale' : 'offline' }
      else entry.host = {
        ...entry.host, ...result, status: usable(entry.connection) ? 'ok' : 'offline',
        question_cards: keepCards(entry.host.question_cards, result.question_cards.map((card) => ({ ...card, runtime_id, host_label: entry.connection.label }))),
      }
      changed()
    }).finally(() => {
      entry.reading = null
      if (entry.again) { entry.again = false; void read(runtime_id) }
    })
    return entry.reading
  }

  /// Follows the saved connections. This machine itself is never remote, and a
  /// removed connection takes its cards with it.
  const sync = (connections: readonly ChatConnection[], local_runtime_id: string) => {
    if (!local_runtime_id) return
    const presentProfiles = new Set(connections.map((c) => c.profile_id))
    for (const profile of [...profileRuntime.keys()]) {
      if (!presentProfiles.has(profile)) profileRuntime.delete(profile)
    }
    const wanted = new Map<string, ChatConnection>()
    for (const connection of connections) {
      if (connection.runtime_id) profileRuntime.set(connection.profile_id, connection.runtime_id)
      const id = connection.runtime_id ?? profileRuntime.get(connection.profile_id) ?? null
      if (!id || id === local_runtime_id) continue
      if (!wanted.has(id) || (!usable(wanted.get(id)!) && usable(connection))) wanted.set(id, connection)
    }
    let dirty = false
    for (const id of [...entries.keys()]) if (!wanted.has(id)) { entries.delete(id); dirty = true }
    for (const [id, connection] of wanted) {
      const entry = entries.get(id)
      if (!entry) {
        entries.set(id, {
          connection, reading: null, again: false, generation: 0,
          host: {
            runtime_id: id, label: connection.label, remote: true, status: usable(connection) ? 'ok' : 'offline',
            questions: 'loading', question_cards: [], needs: 'loading', needs_cards: [], companions: [],
          },
        })
        dirty = true
        void read(id)
        continue
      }
      const was = usable(entry.connection)
      entry.connection = connection
      if (entry.host.label !== connection.label) { entry.host = { ...entry.host, label: connection.label }; dirty = true }
      if (was === usable(connection)) continue
      // Back online: what it had may be answered by now, so it stays stale until read.
      entry.host = { ...entry.host, status: usable(connection) ? (entry.host.questions === 'loading' ? 'ok' : 'stale') : 'offline' }
      dirty = true
      void read(id)
    }
    if (dirty) changed()
  }

  /// Runs a call on the machine a card came from.
  const call = (runtime_id: string): Call => async (method, params) => {
    const entry = entries.get(runtime_id)
    if (!entry) throw new Error('That machine is no longer connected.')
    return rpc(entry.connection, runtime_id, method, params)
  }

  /// Retires a settled card at once, even if the next read fails.
  const retire = (runtime_id: string, kind: 'question' | 'need', id: string) => {
    const entry = entries.get(runtime_id)
    if (!entry) return
    entry.generation += 1
    entry.host = kind === 'question'
      ? { ...entry.host, question_cards: entry.host.question_cards.filter((card) => card.id !== id) }
      : { ...entry.host, needs_cards: entry.host.needs_cards.filter((card) => card.key !== id) }
    changed()
  }

  return {
    sync, read, call, retire,
    hosts: (): NeedsHost[] => [...entries.values()].map((entry) => entry.host),
    refresh: () => Promise.all([...entries.keys()].map(read)).then(() => {}),
  }
}
