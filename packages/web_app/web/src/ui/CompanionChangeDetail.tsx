import { For, Match, Show, Switch, createEffect, createMemo, createSignal, on, onCleanup, type JSX } from 'solid-js'

import {
  EXPIRED_TEXT, FORGET_TEXT, LEGACY_TEXT, REDACTED_TEXT, changeCopyText, changeIdFromMessage, changeLines, changeTitle,
  createChangeCache, requestedChange, type ChangeState,
} from '../lib/companion_change'
import { call, companion } from '../lib/companion_state'
import type { Message } from '../lib/types'

/// Revision R10: a self-change chip that expands in place to show exactly
/// what that event changed. One detail is open at a time; the open chip is
/// tracked by its tool row id, so it survives the transcript re-rendering the
/// row while a turn streams. Opening grows the transcript below the chip
/// (the scroller has `overflow-anchor: none` and nothing here scrolls), so
/// the view stays put; closing a detail that sits wholly above the viewport
/// takes its height back off `scrollTop`, so the visible rows don't jump.

const cache = createChangeCache(call)
const [openKey, setOpenKey] = createSignal<string | null>(null)

/// The chat's notice chip, shared with "Using skill" chips.
export const CHIP = 'companion-ui mt-1.5 flex w-fit max-w-full items-center gap-1.5 rounded-full border border-[var(--border-muted)] bg-[var(--panel)] px-2.5 py-1 text-left text-[12px]'
export const CHIP_BUTTON = `${CHIP} hover:bg-[var(--accent-hover)]`
const LINK = 'shrink-0 text-[12px] text-[var(--accent)] underline underline-offset-2'

const when = (ms: number) => (ms ? new Date(ms).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' }) : '')

function scrollParent(node: HTMLElement): HTMLElement | null {
  for (let at = node.parentElement; at; at = at.parentElement) {
    const overflow = getComputedStyle(at).overflowY
    if ((overflow === 'auto' || overflow === 'scroll') && at.scrollHeight > at.clientHeight) return at
  }
  return null
}

export interface ChangeChipProps {
  message: Message
  companion_id: string
  workspace_id?: string
  thread_id?: string
  /// The chip's text (also the detail's fallback header).
  label: string
  /// Chip content when it differs from `label` (e.g. styled parts).
  content?: JSX.Element
  dim?: boolean
  /// Controls beside the chip (e.g. "Undo"); never nested in the chip button.
  trailing?: JSX.Element
  /// Links inside the detail (e.g. "Open Memory").
  actions?: Array<{ label: string; run: () => void }>
}

export function ChangeChip(props: ChangeChipProps) {
  let root: HTMLDivElement | undefined
  let chip: HTMLButtonElement | undefined
  let panel: HTMLDivElement | undefined
  const key = () => props.message.tool_call_id || props.message.message_id
  const open = () => openKey() === key()
  const detailId = () => `change-detail-${key().replace(/[^A-Za-z0-9_-]/g, '_')}`
  const query = createMemo(() => {
    return {
      companion_id: props.companion_id,
      change_id: changeIdFromMessage(props.message) || undefined,
      workspace_id: props.workspace_id,
      thread_id: props.thread_id,
      tool_call_id: props.message.tool_call_id ?? null,
    }
  })
  const [state, setState] = createSignal<ChangeState>({ state: 'loading' })
  let loads = 0
  const load = () => {
    const ticket = ++loads
    setState({ state: 'loading' })
    void cache.load(query()).then((result) => { if (ticket === loads) setState(result) })
  }
  createEffect(on(open, (now) => { if (now) load() }))
  // A forget or a Memory edit can redact earlier records; drop cached ones.
  createEffect(on(() => companion.snapshot()?.revision, () => cache.forgetCompanion(query().companion_id), { defer: true }))

  const close = (refocus: boolean) => {
    if (!open()) return
    const scroller = root ? scrollParent(root) : null
    const box = panel?.getBoundingClientRect()
    const viewTop = scroller?.getBoundingClientRect().top
    const above = Boolean(box && viewTop !== undefined && box.bottom <= viewTop)
    const height = box ? box.height : 0
    setOpenKey(null)
    if (scroller && above) scroller.scrollTop -= height
    if (refocus) chip?.focus()
  }
  const toggle = () => (open() ? close(false) : setOpenKey(key()))

  createEffect(() => {
    if (!open()) return
    const outside = (event: PointerEvent) => {
      if (root && event.target instanceof Node && !root.contains(event.target)) close(false)
    }
    document.addEventListener('pointerdown', outside, true)
    onCleanup(() => document.removeEventListener('pointerdown', outside, true))
  })

  const keys = (event: KeyboardEvent) => {
    if (event.key !== 'Escape' || !open()) return
    event.preventDefault()
    event.stopPropagation()
    close(true)
  }

  return (
    <div ref={(node) => { root = node }} class="max-w-full" onKeyDown={keys}>
      <div class={`flex max-w-full items-center gap-1.5 ${props.dim ? 'opacity-60' : ''}`}>
        <button
          ref={(node) => { chip = node }}
          type="button"
          class={CHIP_BUTTON}
          aria-expanded={open()}
          aria-controls={detailId()}
          aria-label={`${props.label}. Show what changed`}
          title="Show what changed"
          onClick={toggle}
        >
          <span class="min-w-0 truncate">{props.content ?? props.label}</span>
          <span aria-hidden="true" class={`text-[10px] text-[var(--text-subtle)] transition-transform ${open() ? 'rotate-90' : ''}`}>›</span>
        </button>
        {props.trailing}
      </div>
      <Show when={open()}>
        <div
          ref={(node) => { panel = node }}
          id={detailId()}
          role="region"
          aria-label="What changed"
          class="companion-ui mt-1.5 max-w-full rounded-[10px] border border-[var(--border-muted)] bg-[var(--panel)] p-2.5 text-[12.5px]"
        >
          <ChangeBody state={state()} message={props.message} label={props.label} onRetry={load} />
          <div class="mt-2 flex flex-wrap items-center gap-3">
            <For each={props.actions ?? []}>
              {(action) => <button type="button" class={LINK} onClick={() => { close(false); action.run() }}>{action.label}</button>}
            </For>
            <button type="button" class={`${LINK} ml-auto text-[var(--text-muted)]`} onClick={() => close(true)}>Close</button>
          </div>
        </div>
      </Show>
    </div>
  )
}

function ChangeBody(props: { state: ChangeState; message: Message; label: string; onRetry: () => void }) {
  const header = (title: string, ms: number) => (
    <div class="mb-1.5 flex flex-wrap items-baseline gap-x-2 select-text">
      <span class="font-medium text-[var(--text)]">{title}</span>
      <Show when={when(ms)}><span class="text-[11.5px] text-[var(--text-subtle)]">{when(ms)}</span></Show>
    </div>
  )
  const fallbackTime = () => props.message.created_at_ms ?? 0
  return (
    <Switch>
      <Match when={props.state.state === 'loading'}>
        <p role="status" class="text-[var(--text-muted)]">Loading what changed…</p>
      </Match>
      <Match when={props.state.state === 'error' && props.state}>
        {(failure) => (
          <div role="alert" class="flex flex-wrap items-center gap-2">
            <span class="select-text text-[var(--danger)]">{failure().message}</span>
            <button type="button" class={LINK} onClick={props.onRetry}>Retry</button>
          </div>
        )}
      </Match>
      <Match when={props.state.state === 'unavailable' && props.state}>
        {(gone) => (
          <>
            {header(gone().change ? changeTitle(gone().change!) : props.label, gone().change?.created_at_ms || fallbackTime())}
            <p class="select-text text-[var(--text-muted)]">{gone().reason === 'expired' ? EXPIRED_TEXT : gone().change?.tool === 'forget' ? FORGET_TEXT : REDACTED_TEXT}</p>
          </>
        )}
      </Match>
      <Match when={props.state.state === 'legacy'}>
        <LegacyBody message={props.message} label={props.label} header={header(props.label, fallbackTime())} />
      </Match>
      <Match when={props.state.state === 'ready' && props.state}>
        {(ready) => <ChangeLines state={ready()} header={header(changeTitle(ready().change), ready().change.created_at_ms || fallbackTime())} />}
      </Match>
    </Switch>
  )
}

function ChangeLines(props: { state: Extract<ChangeState, { state: 'ready' }>; header: JSX.Element }) {
  const lines = createMemo(() => changeLines(props.state.change))
  const [copied, setCopied] = createSignal(false)
  const copy = () => {
    void navigator.clipboard?.writeText(changeCopyText(lines())).then(() => {
      setCopied(true)
      setTimeout(() => setCopied(false), 1500)
    }).catch(() => {})
  }
  return (
    <>
      {props.header}
      <Show when={props.state.change.pending}>
        <p class="mb-1.5 select-text text-[11.5px] text-[var(--warning)]">Requested; waiting for your approval.</p>
      </Show>
      <Show when={lines().length} fallback={<p class="select-text text-[var(--text-muted)]">Nothing in the text changed.</p>}>
        <div class="max-h-[320px] overflow-auto rounded-[7px] border border-[var(--border-muted)] text-[12px] leading-[1.5] scrollbar-thin" style={{ 'font-family': 'var(--font-mono)' }}>
          <For each={lines()}>
            {(line) => (
              <div class={`select-text whitespace-pre-wrap break-words px-2 ${
                line.kind === 'add' ? 'diff-bg-add text-[var(--diff-add)]' : line.kind === 'remove' ? 'diff-bg-del text-[var(--danger)]' : 'text-[var(--text-muted)]'
              }`}
              >
                <span aria-label={line.kind === 'add' ? 'added' : line.kind === 'remove' ? 'removed' : undefined}>{line.sign}</span> {line.text || '​'}
              </div>
            )}
          </For>
        </div>
      </Show>
      <div class="mt-1.5 flex flex-wrap items-center gap-3">
        <Show when={props.state.change.truncated}>
          <span class="select-text text-[11.5px] text-[var(--text-subtle)]">Long change, shortened.</span>
        </Show>
        <Show when={lines().length}>
          <button type="button" class={LINK} onClick={copy}>{copied() ? 'Copied' : 'Copy'}</button>
        </Show>
      </div>
    </>
  )
}

function LegacyBody(props: { message: Message; label: string; header: JSX.Element }) {
  const requested = createMemo(() => requestedChange(props.message))
  return (
    <>
      {props.header}
      <p class="select-text text-[var(--text-muted)]">{LEGACY_TEXT}</p>
      <Show when={requested().length}>
        <p class="mt-2 text-[11.5px] font-medium uppercase tracking-wide text-[var(--text-subtle)]">Requested change</p>
        <div class="mt-1 max-h-[240px] overflow-auto rounded-[7px] border border-[var(--border-muted)] px-2 py-1 text-[12px] scrollbar-thin" style={{ 'font-family': 'var(--font-mono)' }}>
          <For each={requested()}>
            {(row) => <div class="select-text whitespace-pre-wrap break-words"><span class="text-[var(--text-subtle)]">{row.name}:</span> {row.value}</div>}
          </For>
        </div>
      </Show>
    </>
  )
}
