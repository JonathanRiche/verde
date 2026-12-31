/// Shared question inbox for the web client (desktop `state/questions.zig`,
/// Android `QuestionInbox`). One instance holds the open cards, the drafts the
/// Needs-you list and a chat's question dock edit together, and the in-flight
/// replies. Cards from paired machines live beside this machine's own and are
/// answered over their connection. Lives outside ui/ so every view shares it.

import { createEffect, createRoot, createSignal, on, untrack } from 'solid-js'

import { connectionRpc } from './connections'
import { unwrapResult } from './live'
import { createRemoteHosts } from './needs_hosts'
import type { NeedsHost } from './needs_you'
import { notifications } from './notify'
import {
  ALREADY_ANSWERED, belongsTo, cardKey, choose, initialDraft, keepCards, listQuestions, maybeAnswered, scopeChanged, sendQuestion, supportsDelegation, supportsQuestions,
  type Question, type QuestionCard, type QuestionDraft, type QuestionReply,
} from './questions'
import { store } from './store'
import type { RpcEnvelope } from './types'

/// Replies ride the interactive HTTP path; polling shares the websocket.
const call = (method: string, params: unknown): Promise<RpcEnvelope> => store.workspaceCall(method, params)
const pollCall = (method: string, params: unknown): Promise<RpcEnvelope> => store.client.call(method, params)
const sameJson = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b)

/// Desktop cadence: recheck every 5 s while a card is open (turn completion
/// and unlinking retire cards without a companions change), otherwise 30 s.
export const BUSY_POLL_MS = 5000
export const IDLE_POLL_MS = 30000
/// Paired machines share one gateway queue with their chats, so ask less often.
export const REMOTE_BUSY_POLL_MS = 10000

/// A hidden tab only reads on when it may announce what it finds.
const mayRead = () => typeof document === 'undefined' || document.visibilityState !== 'hidden' ||
  (notifications.enabled() && notifications.permission() === 'granted')

const without = <T,>(rows: Record<string, T>, key: string): Record<string, T> => {
  const next = { ...rows }
  delete next[key]
  return next
}

function createQuestionState() {
  /// null until `core.status` was read; false on daemons without questions.
  const [supported, setSupported] = createSignal<boolean | null>(null)
  const [delegation, setDelegation] = createSignal<boolean | null>(null)
  const [runtimeId, setRuntimeId] = createSignal('')
  const [cards, setCards] = createSignal<QuestionCard[]>([], { equals: sameJson })
  /// True once this machine answered for the first time.
  const [loaded, setLoaded] = createSignal(false)
  /// The last read failed: cards stay, but nothing can be sent from them.
  const [stale, setStale] = createSignal(false)
  const [remoteHosts, setRemoteHosts] = createSignal<NeedsHost[]>([], { equals: sameJson })
  const [drafts, setDrafts] = createSignal<Record<string, Record<string, QuestionDraft>>>({})
  const [sending, setSending] = createSignal<ReadonlySet<string>>(new Set())
  const [failed, setFailed] = createSignal<Record<string, string>>({})
  /// Bumped when a reply lands, so open chats re-read their answered history.
  const [historyRevision, setHistoryRevision] = createSignal(0)
  /// Settled cards of the chats on screen, by thread, for the transcript.
  const [history, setHistory] = createSignal<Record<string, QuestionCard[]>>({}, { equals: sameJson })
  /// "View details" for a companion card: its view shows the conversation.
  const [detailsRequest, setDetailsRequest] = createSignal<{ companion_id: string; nonce: number } | null>(null)

  let generation = 0
  let loading: Promise<void> | null = null
  let again = false
  let timer: ReturnType<typeof setTimeout> | undefined
  let remoteTimer: ReturnType<typeof setTimeout> | undefined

  const remote = createRemoteHosts(connectionRpc, () => {
    setRemoteHosts(remote.hosts())
    prune()
  })

  /// Drafts and errors go with their cards, and only then: a machine that is
  /// offline keeps its cards, so it keeps what was typed too.
  const prune = () => {
    const keys = new Set([...untrack(cards), ...remote.hosts().flatMap((host) => host.question_cards)].map(cardKey))
    const kept = <T,>(rows: Record<string, T>) => Object.fromEntries(Object.entries(rows).filter(([key]) => keys.has(key)))
    setDrafts(kept)
    setFailed(kept)
  }

  const checkSupport = async (): Promise<boolean | null> => {
    try {
      const response = await call('core.status', {})
      if (response.error || response.ok === false) return supported()
      const result = unwrapResult<{ runtime_id?: unknown }>(response)
      const next = supportsQuestions(result)
      if (typeof result?.runtime_id === 'string') setRuntimeId(result.runtime_id)
      setDelegation(supportsDelegation(result))
      setSupported(next)
      return next
    } catch {
      return supported()
    }
  }

  const schedule = () => {
    clearTimeout(timer)
    if (typeof window === 'undefined') return
    timer = setTimeout(() => void refresh(), cards().length > 0 ? BUSY_POLL_MS : IDLE_POLL_MS)
  }

  /// Concurrent callers share one read; a request during a read reruns once.
  const refresh = (): Promise<void> => {
    if (loading) {
      again = true
      return loading
    }
    loading = load().finally(() => {
      loading = null
      if (again) {
        again = false
        void refresh()
      } else schedule()
    })
    return loading
  }

  const load = async () => {
    if (!store.connected() || !mayRead()) return
    const capable = supported() ?? await checkSupport()
    if (!capable) {
      if (capable === false) { setCards([]); setLoaded(true); setStale(false) } else setStale(true)
      return
    }
    const before = generation
    const read = await listQuestions(pollCall)
    // A list taken before a reply committed would resurrect the card.
    if (generation !== before) {
      again = true
      return
    }
    if (read.status === 'error') { setStale(true); return }
    if (read.status === 'unsupported') setSupported(false)
    setCards((prev) => (read.status === 'ok' ? keepCards(prev, read.cards.filter((card) => card.status === 'open')) : []))
    setLoaded(true)
    setStale(false)
    prune()
  }

  const refreshRemote = async (): Promise<void> => {
    clearTimeout(remoteTimer)
    if (store.connected() && mayRead()) await remote.refresh()
    clearTimeout(remoteTimer)
    if (typeof window === 'undefined') return
    remoteTimer = setTimeout(() => void refreshRemote(), remoteHosts().some((host) => host.question_cards.length > 0 || host.needs_cards.length > 0) ? REMOTE_BUSY_POLL_MS : IDLE_POLL_MS)
  }

  const callFor = (runtime_id: string | undefined) => (runtime_id ? remote.call(runtime_id) : call)

  /// Whether what this card shows is current enough to act on.
  const isStale = (card: Pick<QuestionCard, 'runtime_id'>) => {
    if (!store.connected()) return true
    return card.runtime_id ? remoteHosts().find((host) => host.runtime_id === card.runtime_id)?.status !== 'ok' : stale()
  }

  const draft = (card: QuestionCard, q: Question): QuestionDraft => drafts()[cardKey(card)]?.[q.id] ?? initialDraft(q)
  const setDraft = (card: QuestionCard, q: Question, next: QuestionDraft) => {
    const key = cardKey(card)
    if (sending().has(key)) return
    setDrafts((prev) => ({ ...prev, [key]: { ...prev[key], [q.id]: next } }))
  }
  const pick = (card: QuestionCard, q: Question, option: string | null) => setDraft(card, q, choose(draft(card, q), q, option))

  /// Takes a settled card out of every view at once, even if the next refresh fails.
  const retire = (card: QuestionCard) => {
    if (card.runtime_id) remote.retire(card.runtime_id, 'question', card.id)
    else {
      generation += 1
      setCards((prev) => prev.filter((row) => row.id !== card.id))
    }
    setDrafts((prev) => without(prev, cardKey(card)))
    setHistoryRevision((value) => value + 1)
  }

  /// Answers or a secondary action. Failure keeps the drafts and says so,
  /// unless the card turns out to be answered elsewhere.
  const reply = async (card: QuestionCard, body: QuestionReply): Promise<boolean> => {
    const key = cardKey(card)
    if (sending().has(key) || isStale(card)) return false
    setSending((prev) => new Set(prev).add(key))
    setFailed((prev) => without(prev, key))
    try {
      await sendQuestion(callFor(card.runtime_id), card, body)
      retire(card)
      return true
    } catch (error) {
      if (maybeAnswered(error)) {
        // The daemon uses one code for "closed" and "not now"; the list tells.
        const read = await listQuestions(callFor(card.runtime_id))
        if (read.status === 'ok' && !read.cards.some((row) => row.id === card.id && row.status === 'open')) {
          retire(card)
          store.setNotice(`${ALREADY_ANSWERED}: ${card.title || 'this question'}`)
          return false
        }
      }
      // The choice was made on a scope that is gone: show the new one first.
      if (scopeChanged(error)) await (card.runtime_id ? remote.read(card.runtime_id) : refresh())
      setFailed((prev) => ({ ...prev, [key]: error instanceof Error ? error.message : 'Could not send. Try again.' }))
      return false
    } finally {
      setSending((prev) => {
        const next = new Set(prev)
        next.delete(key)
        return next
      })
      if (card.runtime_id) void remote.read(card.runtime_id)
      else void refresh()
    }
  }

  const forThread = (workspace_id: string, thread_id: string) =>
    cards().filter((card) => belongsTo(card, workspace_id, thread_id))

  const requestDetails = (companion_id: string) => setDetailsRequest({ companion_id, nonce: Date.now() })

  if (typeof window !== 'undefined') {
    // Reconnects may land on an upgraded (or downgraded) daemon.
    createEffect(on(store.connected, (connected) => {
      if (!connected) return
      setSupported(null)
      void refresh()
      void refreshRemote()
    }))
    // The daemon publishes question creation and resolution on `companions`,
    // even for ordinary chats.
    createEffect(on(store.companionsRevision, () => void refresh(), { defer: true }))
    createEffect(() => {
      const catalog = store.connections()
      const local = runtimeId()
      if (catalog) untrack(() => remote.sync(catalog.connections, local))
    })
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState !== 'visible') return
      void refresh()
      void refreshRemote()
    })
  }

  return {
    supported, delegation, runtimeId, cards, loaded, stale, isStale, drafts, draft, setDraft, pick, sending, failed, reply, refresh, forThread,
    historyRevision, detailsRequest, history,
    rememberHistory: (thread_id: string, rows: QuestionCard[]) => setHistory((prev) => ({ ...prev, [thread_id]: rows })), requestDetails,
    remoteHosts, callFor, refreshRemote,
    /// Takes an answered approval of a paired machine out at once.
    retireNeed: (runtime_id: string, id: string) => remote.retire(runtime_id, 'need', id),
  }
}

export const questions = createRoot(createQuestionState)
