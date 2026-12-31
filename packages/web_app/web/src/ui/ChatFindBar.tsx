import { Show, batch, createContext, createEffect, createMemo, createSignal, on, onCleanup, untrack, useContext } from 'solid-js'
import type { Accessor } from 'solid-js'
import { SearchAccessDeniedError, createSearchRequest, loadedHits, matchOrdinal, mergeSearchHits, searchQuery, stepMatch, visibleSearchMessage } from '../lib/chat_find'
import type { FindPosition, SearchHit, SearchOptions, SearchResult } from '../lib/chat_find'
import { applyHighlights, textRanges } from '../lib/dom_highlight'
import { store } from '../lib/store'
import { chatFindKey } from '../lib/keybinds'
import type { LivePane, Message } from '../lib/types'
import { Icon } from './Icons'

const DEFAULT_OPTIONS: SearchOptions = { query: '', caseSensitive: false, includeTools: false }
const mounts = new Map<string, ChatFind>()
export const MAIN_CHAT_FIND = 'companion-main'
export const DRAWER_CHAT_FIND = 'companion-drawer'
export const paneFindKey = (pane: LivePane) => JSON.stringify([pane.workspace_id, pane.pane_id])
export const mountedChatFind = (key: string) => mounts.get(key)

export function handleChatFindKey(event: KeyboardEvent, find: ChatFind | undefined) {
  const action = chatFindKey(event)
  if (!find || !action || (action !== 'open' && !find.open())) return false
  if (action === 'open' && !find.show()) return false
  event.preventDefault()
  event.stopPropagation()
  if (action === 'close') find.close()
  if (action === 'older' || action === 'newer') find.step(action === 'older' ? -1 : 1)
  return true
}

const Reveal = createContext<ChatFind>()
export const ChatFindReveal = Reveal.Provider
export const useChatFindReveal = () => useContext(Reveal)

export function createChatFind(config: {
  key: Accessor<string>
  pane: Accessor<LivePane | null | undefined>
  scroller: () => HTMLElement | undefined
  bodyFor: (message: Message) => string
  mount: (id: string) => void
  unpin: () => void
}) {
  const [open, setOpen] = createSignal(false)
  const [options, setOptions] = createSignal(DEFAULT_OPTIONS)
  const [durable, setDurable] = createSignal<SearchResult | null>(null)
  const [refused, setRefused] = createSignal(false)
  const [loading, setLoading] = createSignal(false)
  const [notice, setNotice] = createSignal('')
  const [wrapped, setWrapped] = createSignal('')
  const [active, setActive] = createSignal<FindPosition>()
  const [domCounts, setDomCounts] = createSignal<Map<string, number>>(new Map())
  const query = createMemo(() => searchQuery(options().query))
  const search = createMemo(() => ({ ...options(), query: query() }))
  let field: HTMLInputElement | undefined
  let restore: HTMLElement | undefined
  let navigation = 0
  let manual = false
  let startNearViewport = false

  const denySearch = () => {
    request.cancel()
    navigation++
    scrollTarget = undefined
    clearPaint?.()
    clearPaint = undefined
    batch(() => {
      setRefused(true)
      setLoading(false)
      setDurable(null)
      setActive(undefined)
      setDomCounts(new Map())
      setWrapped('')
      setNotice('Search is not available for this chat.')
    })
  }

  const request = createSearchRequest((result, failed, denied) => {
    if (denied) { denySearch(); return }
    batch(() => {
      setLoading(false)
      if (result) setRefused(false)
      setDurable(result)
      setNotice(result ? '' : untrack(refused) ? 'Search is not available for this chat.' : failed ? 'History search unavailable. Showing loaded messages.' : 'Searching loaded messages only.')
    })
  })
  const identity = createMemo(() => {
    const pane = config.pane()
    return pane ? store.transcriptIdentity(pane) : ''
  })
  const latestEpoch = createMemo(() => {
    const pane = config.pane()
    return pane ? store.transcriptState(pane).latestEpoch : 0
  })
  const historyDenied = createMemo(() => {
    const pane = config.pane()
    return pane ? store.transcriptState(pane).accessDenied : false
  })
  const revision = createMemo(() => {
    const pane = config.pane()
    return pane ? store.chatSearchRevision(pane) : ''
  })

  const rows = createMemo(() => {
    const pane = config.pane()
    if (!pane || !open() || !query()) return []
    const window = store.transcriptWindow(pane)
    // Read the live tail for local hits even while displaying earlier history.
    const tail = store.messagesFor(pane)
    if (!window) return tail
    const ids = new Set(window.map(row => row.message_id))
    return [...window, ...tail.filter(row => !ids.has(row.message_id))]
  })
  const hitCache = createMemo(() => {
    search()
    return new WeakMap<Message, SearchHit>()
  })
  const local = createMemo(() => (query() && !refused()) ? loadedHits(rows(), search(), config.bodyFor, hitCache()) : [])
  const index = createMemo(() => refused()
    ? { hits: [], count: 0, capped: false }
    : mergeSearchHits(local().map(hit => ({
        ...hit,
        match_count: hit.match_count === 0 ? 0 : (domCounts().get(hit.message_id) ?? hit.match_count),
      })), durable(), options().includeTools))
  const ordinal = () => matchOrdinal(index(), active())
  const displayed = () => {
    const pane = config.pane()
    return pane ? store.transcriptMessagesFor(pane) : []
  }
  const mountedRows = () => [...(config.scroller()?.querySelectorAll<HTMLElement>('[data-transcript-item^="r:"]') ?? [])]

  let clearPaint: (() => void) | undefined
  let observer: MutationObserver | undefined
  let scrollTarget: FindPosition | undefined
  let paintQueued = false
  function paint() {
    paintQueued = false
    observer?.disconnect()
    clearPaint?.()
    clearPaint = undefined
    const host = config.scroller()
    if (!host?.isConnected || !open() || !query() || refused()) return
    const selected = active()
    const known = new Map(rows().map(row => [row.message_id, row]))
    const localCounts = new Map(local().map(hit => [hit.message_id, hit.match_count]))
    const passive: Range[] = []
    let activeRange: Range | undefined
    let activeRow: HTMLElement | undefined
    const counts = new Map<string, number>()
    const clearCounts = new Set<string>()
    for (const row of mountedRows()) {
      const id = row.dataset.transcriptItem!.slice(2)
      const message = known.get(id)
      if (!message || !visibleSearchMessage(message, search().includeTools, message.body)) { clearCounts.add(id); continue }
      const loadedCount = localCounts.get(id) ?? 0
      if (loadedCount === 0) { clearCounts.add(id); continue }
      const occurrence = selected?.id === id ? selected.occurrence : -1
      const hits = textRanges(row, search(), occurrence)
      if (row.querySelector('[data-find-complete]')) counts.set(id, Math.min(hits.count, loadedCount))
      else clearCounts.add(id)
      passive.push(...hits.passive)
      if (occurrence >= 0 && (hits.count || !counts.has(id))) { activeRange = hits.current; activeRow = row }
    }
    const layer = applyHighlights(host, passive, activeRange)
    if (activeRow && !activeRange) activeRow.classList.add('chat-find-active-row')
    clearPaint = () => {
      layer.clear()
      activeRow?.classList.remove('chat-find-active-row')
    }
    if (scrollTarget && activeRow && scrollTarget === selected) {
      const bounds = layer.rect() ?? activeRow.getBoundingClientRect()
      const viewport = host.getBoundingClientRect()
      if (bounds.top < viewport.top + 8 || bounds.bottom > viewport.bottom - 8) {
        host.scrollTop += bounds.top - viewport.top - host.clientHeight / 2 + Math.min(bounds.height, host.clientHeight) / 2
      }
      scrollTarget = undefined
    }
    const previous = domCounts()
    const merged = new Map(previous)
    for (const id of clearCounts) merged.delete(id)
    for (const [id, count] of counts) merged.set(id, count)
    if (previous.size !== merged.size || [...merged].some(([id, count]) => previous.get(id) !== count)) setDomCounts(merged)
    observer ??= new MutationObserver(queuePaint)
    observer.observe(host, { childList: true, characterData: true, subtree: true })
  }
  function queuePaint() {
    if (paintQueued) return
    paintQueued = true
    queueMicrotask(paint)
  }

  const close = (returnFocus = true) => {
    request.cancel()
    navigation++
    scrollTarget = undefined
    observer?.disconnect()
    clearPaint?.()
    clearPaint = undefined
    batch(() => {
      setOpen(false)
      setOptions(DEFAULT_OPTIONS)
      setActive(undefined)
      setDurable(null)
      setRefused(false)
      setDomCounts(new Map())
      setLoading(false)
      setNotice('')
      setWrapped('')
    })
    if (returnFocus) {
      const target = restore?.isConnected && !restore.closest('[inert]') ? restore : config.scroller()
      target?.focus({ preventScroll: true })
    }
    restore = undefined
  }

  const show = (source?: HTMLElement) => {
    if (!config.pane()?.thread_id) return false
    if (!open()) {
      const selected = window.getSelection()
      const host = config.scroller()
      const value = selected?.toString().trim() ?? ''
      const prefill = selected?.anchorNode && selected.focusNode &&
        host?.contains(selected.anchorNode) && host.contains(selected.focusNode) && value.length <= 120 && !/[\r\n]/.test(value) ? value : ''
      const focused = document.activeElement
      restore = source ?? (focused instanceof HTMLElement && focused !== document.body ? focused : undefined)
      batch(() => {
        setOptions({ ...DEFAULT_OPTIONS, query: prefill })
        setOpen(true)
      })
    }
    const focus = () => {
      if (!open()) return
      field?.focus({ preventScroll: true })
      field?.select()
    }
    if (field?.isConnected) focus()
    else queueMicrotask(focus)
    return true
  }

  async function reveal(position: FindPosition) {
    const token = ++navigation
    const route = identity()
    const pane = config.pane()
    if (!pane) return
    const current = () => open() && token === navigation && route === identity()
    config.unpin()
    scrollTarget = position
    setActive(position)
    if (!displayed().some(row => row.message_id === position.id)) {
      if (store.messagesFor(pane).some(row => row.message_id === position.id)) {
        store.latestTranscript(pane, false)
      } else {
        const hit = index().hits.find(row => row.message_id === position.id)
        if (hit?.sort_index == null) {
          if (current()) {
            scrollTarget = undefined
            setNotice('Could not locate that message in history.')
          }
          return
        }
        let jumped = false
        try {
          jumped = await store.jumpTranscript(pane, hit.sort_index, position.id, current)
        } catch (error) {
          if (error instanceof SearchAccessDeniedError) {
            if (current()) denySearch()
            return
          }
        }
        if (!jumped) {
          if (current()) {
            scrollTarget = undefined
            setNotice('Could not locate that message in history.')
          }
          return
        }
      }
    }
    if (!current()) return
    config.mount(position.id)
    queuePaint()
  }

  const step = (direction: -1 | 1) => {
    const next = stepMatch(index(), active(), direction)
    if (!next) return
    const rank = ordinal()
    setWrapped(index().count > 1 && direction < 0 && rank === 1 ? 'Wrapped to newest' :
      index().count > 1 && direction > 0 && rank === index().count ? 'Wrapped to oldest' : '')
    manual = true
    void reveal(next)
  }

  createEffect(() => {
    const key = config.key()
    mounts.set(key, api)
    onCleanup(() => { if (mounts.get(key) === api) mounts.delete(key) })
  })
  createEffect(on(identity, () => close(false), { defer: true }))
  createEffect(on(() => store.focusedPane()?.pane_id, (focusedId) => {
    const pane = config.pane()
    if (open() && pane && config.key() !== MAIN_CHAT_FIND && config.key() !== DRAWER_CHAT_FIND && focusedId !== pane.pane_id) {
      close(false)
    }
  }, { defer: true }))
  createEffect(on(latestEpoch, () => { navigation++; scrollTarget = undefined; manual = true }, { defer: true }))
  createEffect(on([open, historyDenied], ([opened, denied]) => { if (opened && denied) denySearch() }))
  createEffect(on([open, search], ([opened, terms]) => {
    navigation++
    manual = false
    scrollTarget = undefined
    const host = config.scroller()
    startNearViewport = !!host && host.scrollHeight - host.scrollTop - host.clientHeight >= 96
    batch(() => {
      setDurable(null)
      setActive(undefined)
      setDomCounts(new Map())
      setNotice(refused() ? 'Search is not available for this chat.' : opened && options().query.trim() && !terms.query ? 'Search text is too long.' : '')
      setWrapped('')
    })
  }))
  createEffect(on([open, search, identity, revision], ([opened, terms]) => {
    const pane = config.pane()
    if (!opened || !terms.query || !pane?.thread_id) { request.cancel(); setLoading(false); return }
    setLoading(true)
    request.run(store.connectionFor(pane) !== 'local', current => store.searchTranscript(pane, terms, current))
  }))
  createEffect(on(wrapped, value => {
    if (!value) return
    const timer = setTimeout(() => setWrapped(''), 1800)
    onCleanup(() => clearTimeout(timer))
  }))
  createEffect(on(index, (matches) => {
    if (!query() || !matches.count) {
      if (untrack(active)) setActive(undefined)
      return
    }
    const prior = untrack(active)
    if (prior && matchOrdinal(matches, prior)) {
      const row = matches.hits.find(hit => hit.message_id === prior.id)!
      if (prior.occurrence >= row.match_count) setActive({ id: prior.id, occurrence: row.match_count - 1 })
      return
    }
    if (prior) setActive(undefined)
    if (manual) return
    let next: FindPosition | undefined
    if (startNearViewport) {
      const viewport = config.scroller()?.getBoundingClientRect()
      const available = new Map(matches.hits.map(hit => [hit.message_id, hit]))
      const rows = mountedRows().filter(row => available.has(row.dataset.transcriptItem!.slice(2)))
      const near = viewport && (rows.find(row => {
        const bounds = row.getBoundingClientRect()
        return bounds.bottom > viewport.top && bounds.top < viewport.bottom
      }) ?? rows.findLast(row => row.getBoundingClientRect().bottom <= viewport.top))
      if (near) next = { id: near.dataset.transcriptItem!.slice(2), occurrence: 0 }
    }
    next ??= stepMatch(matches, undefined, -1)
    if (next) {
      manual = true
      void reveal(next)
    }
  }))
  createEffect(() => { open(); query(); options(); active(); rows(); refused(); queuePaint() })
  onCleanup(() => close(false))

  const api = {
    open, show, close, step, options, index, ordinal, loading, notice, wrapped, active, search,
    setOptions: (patch: Partial<SearchOptions>) => setOptions(value => ({ ...value, ...patch })),
    input: (node: HTMLInputElement) => { field = node },
  }
  return api
}

type ChatFind = ReturnType<typeof createChatFind>

export function ChatSearchButton(props: { onClick: (button: HTMLButtonElement) => void; disabled?: boolean; class?: string }) {
  return <button type="button" class={`chat-find-button ${props.class ?? ''}`} aria-label="Find in chat"
    title="Find in chat (Ctrl+F or ⌘F)" disabled={props.disabled} onClick={event => props.onClick(event.currentTarget)}>
    <Icon name="search" class="h-5 w-5" />
  </button>
}

export function ChatFindBar(props: { find: ChatFind }) {
  const find = props.find
  return <Show when={find.open()}>
    <div class="chat-find-bar" role="search" aria-label="Find in chat" data-chat-find-bar
      onKeyDown={event => {
        if (event.isComposing || event.defaultPrevented) return
        if (event.key === 'Escape') {
          event.preventDefault()
          event.stopPropagation()
          find.close()
        }
      }}>
      <div class="chat-find-controls">
        <input ref={find.input} type="search" aria-label="Search in chat" placeholder="Search in chat…"
          autocomplete="off" autocapitalize="off" spellcheck={false} value={find.options().query}
          onInput={event => find.setOptions({ query: event.currentTarget.value })}
          onKeyDown={event => {
            if (event.key !== 'Enter' || event.isComposing) return
            event.preventDefault()
            find.step(event.shiftKey ? 1 : -1)
          }} />
        <output class="chat-find-count" aria-live="polite" aria-busy={find.loading()}>
          {find.ordinal()} / {find.index().capped && find.index().count <= 500 ? '500' : find.index().count}{find.index().capped ? '+' : ''}
          <Show when={find.loading()}><span aria-label="Searching" class="chat-find-loading">…</span></Show>
        </output>
        <button type="button" aria-label="Match case" aria-pressed={find.options().caseSensitive}
          onClick={() => find.setOptions({ caseSensitive: !find.options().caseSensitive })}>Aa</button>
        <button type="button" aria-label="Include tool details" aria-pressed={find.options().includeTools}
          onClick={() => find.setOptions({ includeTools: !find.options().includeTools })}>Tools</button>
        <button type="button" aria-label="Older match" disabled={!find.index().count} onClick={() => find.step(-1)}>↑</button>
        <button type="button" aria-label="Newer match" disabled={!find.index().count} onClick={() => find.step(1)}>↓</button>
        <button type="button" aria-label="Close find" onClick={() => find.close()}>×</button>
      </div>
      <Show when={find.notice() || find.wrapped()}><p class="chat-find-note" role="status">{find.notice() || find.wrapped()}</p></Show>
    </div>
  </Show>
}

export function EarlierMessagesBar(props: { onLatest: () => void }) {
  return <div class="chat-find-history"><span>Viewing earlier messages</span><button type="button" onClick={props.onLatest}>Jump to latest</button></div>
}
