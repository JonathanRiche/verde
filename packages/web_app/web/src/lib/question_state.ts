/// Shared question inbox for the web client (desktop `state/questions.zig`,
/// Android `QuestionInbox`). One instance holds the open cards, the drafts the
/// Needs-you list and a chat's question dock edit together, and the in-flight
/// replies. Lives outside ui/ so every view shares it.

import { createEffect, createRoot, createSignal, on } from 'solid-js'

import { unwrapResult } from './live'
import {
  belongsTo, choose, initialDraft, listQuestions, sendQuestion, supportsQuestions,
  type Question, type QuestionAction, type QuestionAnswer, type QuestionCard, type QuestionDraft,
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

function createQuestionState() {
  /// null until `core.status` was read; false on daemons without questions.
  const [supported, setSupported] = createSignal<boolean | null>(null)
  const [cards, setCards] = createSignal<QuestionCard[]>([], { equals: sameJson })
  const [drafts, setDrafts] = createSignal<Record<string, Record<string, QuestionDraft>>>({})
  const [sending, setSending] = createSignal<ReadonlySet<string>>(new Set())
  const [failed, setFailed] = createSignal<Record<string, string>>({})
  /// Bumped when a reply lands, so open chats re-read their answered history.
  const [historyRevision, setHistoryRevision] = createSignal(0)
  /// "View details" for a companion card: its view shows the conversation.
  const [detailsRequest, setDetailsRequest] = createSignal<{ companion_id: string; nonce: number } | null>(null)

  let generation = 0
  let loading: Promise<void> | null = null
  let again = false
  let timer: ReturnType<typeof setTimeout> | undefined

  const checkSupport = async (): Promise<boolean | null> => {
    try {
      const response = await call('core.status', {})
      if (response.error || response.ok === false) return supported()
      const next = supportsQuestions(unwrapResult(response))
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
    if (!store.connected() || (typeof document !== 'undefined' && document.visibilityState === 'hidden')) return
    const capable = supported() ?? await checkSupport()
    if (!capable) {
      if (capable === false) setCards([])
      return
    }
    const before = generation
    const read = await listQuestions(pollCall)
    // A list taken before a reply committed would resurrect the card.
    if (generation !== before) {
      again = true
      return
    }
    if (read.status === 'unsupported') {
      setSupported(false)
      setCards([])
      return
    }
    if (read.status !== 'ok') return
    const open = read.cards.filter((card) => card.status === 'open')
    setCards(open)
    // Stale cards disappear with their drafts and errors.
    const ids = new Set(open.map((card) => card.id))
    setDrafts((prev) => Object.fromEntries(Object.entries(prev).filter(([id]) => ids.has(id))))
    setFailed((prev) => Object.fromEntries(Object.entries(prev).filter(([id]) => ids.has(id))))
  }

  const draft = (card: QuestionCard, q: Question): QuestionDraft => drafts()[card.id]?.[q.id] ?? initialDraft(q)
  const setDraft = (card: QuestionCard, q: Question, next: QuestionDraft) => {
    if (sending().has(card.id)) return
    setDrafts((prev) => ({ ...prev, [card.id]: { ...prev[card.id], [q.id]: next } }))
  }
  const pick = (card: QuestionCard, q: Question, option: string | null) => setDraft(card, q, choose(draft(card, q), q, option))

  /// Answers or a secondary action. Success retires the card at once, even if
  /// the next refresh fails; failure keeps the drafts and says so.
  const reply = async (card: QuestionCard, body: { answers: QuestionAnswer[] } | { action: QuestionAction }): Promise<boolean> => {
    if (sending().has(card.id)) return false
    setSending((prev) => new Set(prev).add(card.id))
    setFailed((prev) => {
      const next = { ...prev }
      delete next[card.id]
      return next
    })
    try {
      await sendQuestion(call, card, body)
      generation += 1
      setCards((prev) => prev.filter((row) => row.id !== card.id))
      setDrafts((prev) => {
        const next = { ...prev }
        delete next[card.id]
        return next
      })
      setHistoryRevision((value) => value + 1)
      return true
    } catch (error) {
      setFailed((prev) => ({ ...prev, [card.id]: error instanceof Error ? error.message : 'Could not send. Try again.' }))
      return false
    } finally {
      setSending((prev) => {
        const next = new Set(prev)
        next.delete(card.id)
        return next
      })
      void refresh()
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
    }))
    // The daemon publishes question creation and resolution on `companions`,
    // even for ordinary chats.
    createEffect(on(store.companionsRevision, () => void refresh(), { defer: true }))
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState === 'visible') void refresh()
    })
  }

  return {
    supported, cards, drafts, draft, setDraft, pick, sending, failed, reply, refresh, forThread,
    historyRevision, detailsRequest, requestDetails,
  }
}

export const questions = createRoot(createQuestionState)
