import { For, Show, createEffect, createMemo, createSignal, onCleanup } from 'solid-js'

import {
  ISSUE_FILTERS, createIssuePicker, issueRowMeta, labelColor, updatedLabel,
  type IssueFilter, type IssueSummary,
} from '../lib/issues'
import { store } from '../lib/store'
import { containModalFocus } from './Overlays'
import { Spinner } from './Icons'

const focusRing = 'outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent)]'
const identity = (issue: IssueSummary) => `${issue.ref.repository}#${issue.ref.key}`

/// Command palette "Start from GitHub issue…": filter tabs, GitHub search,
/// Enter opens the chat already linked to the issue or starts a new chat with
/// the issue attached (Shift+Enter / "New chat" always starts a new one).
export function IssuePicker() {
  return (
    <Show when={store.issues.pickerWorkspace()} keyed>
      {(workspaceId) => <IssuePickerSheet workspaceId={workspaceId} />}
    </Show>
  )
}

function IssuePickerSheet(props: { workspaceId: string }) {
  const close = () => store.issues.closePicker()
  const picker = createIssuePicker({ list: (params) => store.issues.list(props.workspaceId, params) })
  onCleanup(picker.dispose)
  void picker.load()

  let panel: HTMLDivElement | undefined
  let field: HTMLInputElement | undefined
  let list: HTMLUListElement | undefined
  const tabs: HTMLButtonElement[] = []
  containModalFocus(() => true, () => panel, () => field)

  const [now, setNow] = createSignal(Date.now())
  const tick = window.setInterval(() => setNow(Date.now()), 30_000)
  onCleanup(() => window.clearInterval(tick))

  const rows = createMemo(() => picker.rows())
  const shown = createMemo(() => picker.shown())
  const candidates = () => picker.base().result?.candidates ?? []
  const repo = () => shown().result?.repo ?? picker.base().result?.repo ?? null
  // Focus follows the issue, not the row index, across reloads.
  const [activeId, setActiveId] = createSignal<string | null>(null)
  const activeIndex = createMemo(() => {
    const index = rows().findIndex((row) => identity(row) === activeId())
    return index >= 0 ? index : rows().length ? 0 : -1
  })
  const active = () => rows()[activeIndex()]
  const [keyboard, setKeyboard] = createSignal(false)
  const [listFocused, setListFocused] = createSignal(false)
  const [busy, setBusy] = createSignal(false)

  const move = (delta: number | 'first' | 'last') => {
    const all = rows()
    if (!all.length) return
    const next = delta === 'first' ? 0 : delta === 'last' ? all.length - 1 : Math.max(0, Math.min(all.length - 1, activeIndex() + delta))
    setActiveId(identity(all[next]))
  }
  createEffect(() => {
    const index = activeIndex()
    queueMicrotask(() => list?.querySelector(`[data-index="${index}"]`)?.scrollIntoView({ block: 'nearest' }))
  })

  const pick = async (issue: IssueSummary | undefined, forceNew: boolean) => {
    if (!issue || busy()) return
    setBusy(true)
    close()
    await store.issues.startFrom(props.workspaceId, issue, forceNew)
  }

  const onListKey = (event: KeyboardEvent) => {
    if (event.isComposing || event.keyCode === 229) return
    if (event.key === 'ArrowDown') move(1)
    else if (event.key === 'ArrowUp') move(-1)
    else if (event.key === 'Home' && event.target !== field) move('first')
    else if (event.key === 'End' && event.target !== field) move('last')
    else if (event.key === 'Enter' || (event.key === ' ' && event.target !== field)) void pick(active(), event.shiftKey)
    else return
    event.preventDefault()
  }

  const selectTab = (filter: IssueFilter, focus: boolean) => {
    picker.setFilter(filter)
    setActiveId(null)
    if (focus) queueMicrotask(() => tabs[ISSUE_FILTERS.findIndex((row) => row.id === filter)]?.focus())
  }
  const onTabKey = (event: KeyboardEvent, index: number) => {
    const count = ISSUE_FILTERS.length
    const next = event.key === 'ArrowRight' ? (index + 1) % count
      : event.key === 'ArrowLeft' ? (index - 1 + count) % count
        : event.key === 'Home' ? 0 : event.key === 'End' ? count - 1 : -1
    if (next < 0) return
    event.preventDefault()
    selectTab(ISSUE_FILTERS[next].id, true)
  }

  const error = () => picker.base().status === 'error' ? picker.base().error : picker.searchError()
  const loading = () => picker.base().status === 'loading' && !picker.base().result
  const updated = () => {
    const state = shown()
    return state.status === 'ready' || state.result ? updatedLabel(state.result?.cached_at_ms || state.received_at_ms, now()) : ''
  }

  return (
    <div class="anim-fade absolute inset-0 z-40 bg-black/55" onClick={close}>
      <div
        class="palette-panel anim-pop mx-auto flex max-w-[640px] flex-col overflow-hidden border-[var(--border-muted)] bg-[var(--panel)] shadow-[0_24px_80px_rgba(0,0,0,0.55)] max-md:h-full max-md:pt-[var(--safe-top)] max-md:pb-[var(--safe-bottom)] md:mt-[10vh] md:max-h-[76%] md:rounded-[10px] md:border"
        role="dialog"
        aria-label="Start from GitHub issue"
        aria-modal="true"
        tabindex="-1"
        ref={(node) => { panel = node }}
        onClick={(event) => event.stopPropagation()}
        onKeyDown={(event) => {
          setKeyboard(true)
          if (event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); close() }
        }}
        onPointerDown={() => setKeyboard(false)}
      >
        <div class="flex shrink-0 items-center gap-2 border-b border-[var(--border-muted)] px-4 py-2.5">
          <div class="min-w-0 flex-1 truncate text-[14px] font-medium select-none">Start from GitHub issue</div>
          <Show when={candidates().length > 1} fallback={<Show when={repo()}>{(current) => <span class="mono min-w-0 truncate text-[12px] text-[var(--text-subtle)]">{current().repository}</span>}</Show>}>
            <select
              class={`h-8 max-w-[45%] min-w-0 cursor-pointer rounded-[7px] border border-[var(--border-muted)] bg-[var(--panel)] px-2 text-[12.5px] text-[var(--text)] ${focusRing}`}
              aria-label="Repository"
              value={picker.root() ?? repo()?.root ?? ''}
              onChange={(event) => { setActiveId(null); picker.setRoot(event.currentTarget.value || null) }}
            >
              <For each={candidates()}>{(candidate) => <option value={candidate.root}>{candidate.repository} ({candidate.name})</option>}</For>
            </select>
          </Show>
          <button type="button" class={`min-h-[32px] shrink-0 rounded-[7px] px-2.5 text-[13px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] ${focusRing}`} onClick={close}>Cancel</button>
        </div>
        <div class="flex shrink-0 flex-wrap items-center gap-1 px-3 pt-2" role="tablist" aria-label="Issue filter">
          <For each={ISSUE_FILTERS}>
            {(filter, index) => (
              <button
                ref={(node) => { tabs[index()] = node }}
                type="button"
                role="tab"
                aria-selected={picker.filter() === filter.id}
                tabIndex={picker.filter() === filter.id ? 0 : -1}
                class={`h-7 rounded-full px-3 text-[12.5px] ${focusRing} ${picker.filter() === filter.id
                  ? 'bg-[var(--accent-hover)] text-[var(--text)]'
                  : 'text-[var(--text-muted)] hover:bg-[var(--panel-alt)] hover:text-[var(--text)]'}`}
                onClick={() => selectTab(filter.id, false)}
                onKeyDown={(event) => onTabKey(event, index())}
              >{filter.label}</button>
            )}
          </For>
        </div>
        <div class="flex shrink-0 items-center border-b border-[var(--border-muted)]">
          <input
            class="min-w-0 flex-1 bg-transparent px-4 py-2.5 text-[16px] outline-none placeholder:text-[var(--text-subtle)] md:text-[14.5px]"
            placeholder="Filter, or search GitHub (label:bug, author:me…)"
            role="combobox"
            aria-expanded="true"
            aria-controls="issue-picker-results"
            aria-activedescendant={activeIndex() >= 0 ? `issue-row-${activeIndex()}` : undefined}
            aria-label="Search issues"
            autocomplete="off"
            autocapitalize="none"
            spellcheck={false}
            ref={(node) => { field = node }}
            value={picker.query()}
            onInput={(event) => { picker.setQuery(event.currentTarget.value); setActiveId(null) }}
            onKeyDown={onListKey}
          />
          <Show when={picker.searching()}><Spinner class="mr-3 h-4 w-4 text-[var(--text-subtle)]" /></Show>
        </div>
        <Show when={picker.note()}>
          {(note) => <p class="shrink-0 px-4 pt-2 text-[12.5px] text-[var(--text-muted)]" role="status">{note()}</p>}
        </Show>
        <Show when={error()}>
          {(failure) => (
            <div class="flex shrink-0 items-center gap-2 px-4 pt-2 text-[12.5px]" role="alert">
              <span class="min-w-0 flex-1 cursor-text truncate text-[var(--warning)] select-text" title={failure().message}>{failure().message}</span>
              <button type="button" class={`shrink-0 rounded-[6px] border border-[var(--border-muted)] px-2 py-0.5 text-[12px] hover:bg-[var(--accent-hover)] ${focusRing}`} onClick={() => picker.retry()}>Retry</button>
            </div>
          )}
        </Show>
        <ul
          id="issue-picker-results"
          role="listbox"
          aria-label="Issues"
          tabIndex={rows().length ? 0 : -1}
          aria-activedescendant={activeIndex() >= 0 ? `issue-row-${activeIndex()}` : undefined}
          class="min-h-0 flex-1 overflow-y-auto overscroll-contain p-1.5 outline-none scrollbar-thin"
          ref={(node) => { list = node }}
          onFocus={() => setListFocused(true)}
          onBlur={() => setListFocused(false)}
          onKeyDown={onListKey}
        >
          <For each={rows()} fallback={
            <li class="px-3 py-10 text-center text-[13px] text-[var(--text-subtle)]" role="presentation">
              <Show when={!loading()} fallback={<span class="inline-flex items-center gap-2"><Spinner class="h-4 w-4" />Loading issues…</span>}>
                <Show when={!error()}>
                  <span class="text-[var(--text-muted)]">
                    {picker.searching() ? 'Searching GitHub…' : picker.query().trim() ? `No issues match “${picker.query().trim()}”` : 'No issues here.'}
                  </span>
                </Show>
              </Show>
            </li>
          }>
            {(issue, index) => (
              <li
                id={`issue-row-${index()}`}
                data-index={index()}
                role="option"
                aria-selected={index() === activeIndex()}
                class={`flex min-h-[44px] cursor-pointer scroll-my-2 flex-col justify-center gap-0.5 rounded-[7px] px-3 py-1.5 text-[14px] select-none lg:min-h-[34px] ${index() === activeIndex() ? 'bg-[var(--accent-hover)]' : ''} ${
                  index() === activeIndex() && keyboard() && listFocused() ? 'outline outline-2 -outline-offset-2 outline-[var(--accent)]' : ''}`}
                onMouseMove={() => { if (activeIndex() !== index()) setActiveId(identity(issue)) }}
                onClick={(event) => void pick(issue, event.shiftKey)}
              >
                <div class="flex min-w-0 items-baseline gap-2">
                  <span class="mono shrink-0 text-[12.5px] text-[var(--text-subtle)]">#{issue.ref.key}</span>
                  <span class="min-w-0 flex-1 truncate">{issue.ref.title}</span>
                  <Show when={issue.chats?.length}>
                    <button
                      type="button"
                      tabIndex={-1}
                      class="shrink-0 rounded-[6px] px-1.5 text-[11.5px] text-[var(--text-muted)] hover:bg-[var(--panel-alt)] hover:text-[var(--text)]"
                      title="Start a new chat even though one is linked (Shift+Enter)"
                      onClick={(event) => { event.stopPropagation(); void pick(issue, true) }}
                    >New chat</button>
                  </Show>
                </div>
                <div class="flex min-w-0 flex-wrap items-center gap-x-1.5 gap-y-0.5 pl-[calc(1ch+0.5rem)] text-[11.5px] text-[var(--text-subtle)]">
                  <For each={issue.labels ?? []}>
                    {(label) => (
                      <span class="palette-tag inline-flex max-w-[12rem] items-center gap-1 truncate text-[10.5px] text-[var(--text-muted)]">
                        <Show when={labelColor(label.color)}>{(color) => <span class="h-2 w-2 shrink-0 rounded-full" style={{ background: color() }} aria-hidden="true" />}</Show>
                        {label.name}
                      </span>
                    )}
                  </For>
                  <span class="truncate">{issueRowMeta(issue, now())}</span>
                  <Show when={issue.chats?.[0]}>
                    {(chat) => (
                      <span class="palette-tag max-w-[16rem] truncate text-[10.5px] text-[var(--accent-hi)]" title="Enter opens this chat">
                        Chat: {chat().title || 'Untitled chat'}
                      </span>
                    )}
                  </Show>
                </div>
              </li>
            )}
          </For>
        </ul>
        <div class="flex shrink-0 flex-wrap items-center gap-x-2 gap-y-1 border-t border-[var(--border-muted)] px-4 py-2 text-[12px] text-[var(--text-subtle)]">
          <Show when={updated()}>
            <span>{updated()}</span>
            <span aria-hidden="true">·</span>
          </Show>
          <button
            type="button"
            class={`rounded-[5px] px-1 text-[var(--text-muted)] hover:text-[var(--text)] disabled:opacity-50 ${focusRing}`}
            disabled={picker.base().status === 'loading'}
            onClick={() => picker.refresh()}
          >Refresh</button>
          <Show when={picker.canLoadMore()}>
            <button
              type="button"
              class={`rounded-[5px] px-1 text-[var(--text-muted)] hover:text-[var(--text)] ${focusRing}`}
              onClick={() => picker.loadMore()}
            >Load more</button>
          </Show>
          <span class="ml-auto hidden lg:inline">Enter opens · Shift+Enter new chat</span>
        </div>
      </div>
    </div>
  )
}
