/// Shared "Needs you" state: one count, one inbox and one cue, whichever
/// control shows them. Joins this machine's lists with those of the paired
/// ones; the rules live in `needs_you.ts`.

import { createEffect, createMemo, createRoot, createSignal, on, untrack } from 'solid-js'

import { companion } from './companion_state'
import { fetchNeeds, type NeedsCard, type R2Read } from './companion_r2'
import { optionalRead } from './needs_hosts'
import { EMPTY_CUE, cueText, freshCue, mergeNeeds, type Cue, type NeedsHost } from './needs_you'
import { NEEDS_YOU_KEY, notifications, notifyNeedsYou } from './notify'
import { questions } from './question_state'
import { cardKey, type QuestionCard } from './questions'
import { store } from './store'

const RETRY_MS = 10000
const sameJson = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b)
const readNeeds = optionalRead((method, params) => store.client.call(method, params))

/// Approvals the web already sees in the snapshot, as needs-you cards.
export function approvalCards(filter: (workspace_id: string, thread_id: string) => boolean = () => true): NeedsCard[] {
  return store.needsYou()
    .filter((row) => filter(row.workspace_id, row.local_thread_id))
    .map((row) => ({
      kind: 'approval' as const,
      key: `approval:${row.workspace_id}:${row.local_thread_id}:${row.approval?.call_id ?? ''}`,
      companion_id: '',
      title: row.title,
      body: row.approval_card.text,
      cut: row.approval_card.cut,
      meta: '',
      workspace_id: row.workspace_id,
      thread_id: row.local_thread_id,
      approval_id: '',
      request_id: '',
      schedule_id: '',
      turn_id: row.approval?.turn_id ?? '',
      call_id: row.approval?.call_id ?? '',
      pane_only: row.remote,
      created_at_ms: 0,
      workspace_label: row.workspace_label,
    }))
}

/// Whether the card itself can be seen right now, in a chat or in the inbox.
function cardOnScreen(card: QuestionCard): boolean {
  if (document.visibilityState === 'hidden') return false
  const key = cardKey(card)
  return [...document.querySelectorAll<HTMLElement>('[data-question-key]')].some((node) => {
    if (node.dataset.questionKey !== key) return false
    const box = node.getBoundingClientRect()
    return box.width > 0 && box.height > 0 && box.bottom > 0 && box.right > 0 && box.top < window.innerHeight && box.left < window.innerWidth
  })
}

function createNeedsState() {
  const [local, setLocal] = createSignal<R2Read<NeedsCard[]> | null>(null, { equals: sameJson })
  const [failed, setFailed] = createSignal(false)
  let reading: Promise<void> | null = null
  let again = false
  let retry: ReturnType<typeof setTimeout> | undefined

  const read = async () => {
    if (!store.connected()) return
    const result = await fetchNeeds(readNeeds)
    // A failed read keeps the last list and says it may be out of date.
    setFailed(result.status === 'error')
    if (result.status !== 'error') setLocal(result)
    clearTimeout(retry)
    if (result.status === 'error' && typeof window !== 'undefined') retry = setTimeout(() => void refreshLocal(), RETRY_MS)
  }
  const refreshLocal = (): Promise<void> => {
    if (reading) {
      again = true
      return reading
    }
    reading = read().finally(() => {
      reading = null
      if (again) { again = false; void refreshLocal() }
    })
    return reading
  }

  const hosts = createMemo<NeedsHost[]>(() => {
    const owned = new Set([
      ...companion.companions().map((row) => row.thread_id),
      ...companion.crewIndex().filter((row) => !row.host).map((row) => row.thread_id),
    ])
    const needs = local()
    const structured = questions.supported() !== false
    return [{
      runtime_id: questions.runtimeId(),
      label: '',
      remote: false,
      status: !store.connected() ? 'offline' : questions.stale() || failed() ? 'stale' : 'ok',
      questions: !questions.loaded() ? 'loading' : structured ? 'ok' : 'unsupported',
      question_cards: questions.cards(),
      needs: !needs ? 'loading' : needs.status === 'ok' ? 'ok' : 'unsupported',
      needs_cards: needs?.status === 'ok' ? needs.value : [],
      companions: companion.companions(),
      approvals: approvalCards().map((card) => ({ card, owned: owned.has(card.thread_id) })),
    }, ...questions.remoteHosts()]
  })
  const inbox = createMemo(() => mergeNeeds(hosts()))
  const total = createMemo(() => inbox().total)

  /// The card the inbox should show first, from the cue's Answer.
  const [target, setTarget] = createSignal<{ key: string } | null>(null)
  const isOpen = () => companion.mainView() === 'needs'
  const open = (key?: string) => {
    store.setDrawerOpen(false)
    dismissCue()
    setTarget(key ? { key } : null)
    void companion.openMain('needs')
    refresh()
  }
  const refresh = () => {
    void questions.refresh()
    void questions.refreshRemote()
    void refreshLocal()
  }

  // ---- Cue --------------------------------------------------------------------
  const [cue, setCue] = createSignal<Cue | null>(null)
  const dismissCue = () => setCue(null)
  let state = EMPTY_CUE
  const announce = () => {
    const next = freshCue(state, untrack(hosts), {
      enabled: notifications.enabled(), onScreen: (card) => (untrack(isOpen) && document.visibilityState !== 'hidden') || cardOnScreen(card),
    })
    state = next.state
    if (!next.cue) return
    const cards = [...(untrack(cue)?.cards ?? []), ...next.cue.cards]
    setCue({ cards, text: cueText(cards) })
    // The page's own cue is enough while the user looks at it.
    if (document.visibilityState === 'hidden') void notifyNeedsYou(null, () => open())
    else if (!document.hasFocus()) void notifyNeedsYou(next.cue.text, () => open(cards.length === 1 ? cardKey(cards[0]!) : undefined))
  }
  /// Drops what was answered elsewhere or came into view since.
  const trimCue = () => {
    const now = untrack(cue)
    if (!now) return
    const listed = new Set(untrack(inbox).questions.map((item) => item.key))
    const cards = now.cards.filter((card) => listed.has(cardKey(card)) && !cardOnScreen(card))
    if (cards.length !== now.cards.length) setCue(cards.length > 0 ? { cards, text: cueText(cards) } : null)
  }

  if (typeof window !== 'undefined') {
    createEffect(on([store.connected, store.companionsRevision, () => store.needsYou().length], () => void refreshLocal()))
    // After the views updated, so a card shown in its own chat is not announced.
    createEffect(on(hosts, () => { setTimeout(() => { announce(); trimCue() }, 0) }))
    createEffect(() => { if (isOpen()) dismissCue() })
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState !== 'visible') return
      void refreshLocal()
      trimCue()
    })
    navigator.serviceWorker?.addEventListener('message', (event: MessageEvent) => {
      if (event.data?.type === 'verde:notification-focus' && event.data.key === NEEDS_YOU_KEY) open()
    })
    const url = new URL(location.href)
    if (url.searchParams.get('notification-pane') === NEEDS_YOU_KEY) {
      url.searchParams.delete('notification-pane')
      history.replaceState(history.state, '', url)
      open()
    }
  }

  return {
    hosts, inbox, total, isOpen, open, refresh, refreshLocal, target, clearTarget: () => setTarget(null), cue, dismissCue,
    /// Workspace requests and proposals need a newer daemon.
    requestsUnsupported: () => local()?.status === 'unsupported',
  }
}

export const needs = createRoot(createNeedsState)
