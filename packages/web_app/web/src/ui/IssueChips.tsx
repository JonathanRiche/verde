import { For, Show, createEffect, createMemo, createSignal, onCleanup } from 'solid-js'
import { Portal } from 'solid-js/web'

import {
  hasIssueBlock, issueCardLabel, issueChipImagesNote, issueChipLabel, issueSegments, issueShortLabel, issueWebUrl,
  type IssueBlock, type IssueChip, type IssueRef,
} from '../lib/issues'
import { store } from '../lib/store'
import type { LivePane } from '../lib/types'
import { Icon, Spinner } from './Icons'
import { MentionAwareText } from './MentionChips'

const focusRing = 'outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent)]'

// ---- Composer chips ---------------------------------------------------------

/// Issue chips above the prompt: spinner while `issue.view` runs, then
/// "#123 Title"; failures stay as one selectable line with Retry. Each chip
/// is a Tab stop; Delete or Backspace removes the focused chip.
export function IssueComposerChips(props: { pane: LivePane }) {
  const chips = () => store.issues.chips(props.pane)
  let row: HTMLDivElement | undefined
  const remove = (chip: IssueChip, refocus: boolean) => {
    const prompt = row?.closest('form')?.querySelector('textarea')
    store.issues.remove(props.pane, chip.id)
    if (refocus) queueMicrotask(() => prompt?.focus())
  }
  return (
    <Show when={chips().length > 0}>
      <div ref={(node) => { row = node }} class="mb-2 flex flex-wrap gap-1.5" role="list" aria-label="Attached issues">
        <For each={chips()}>
          {(chip) => (
            <div
              role="listitem"
              class={`flex max-w-full min-w-0 items-center gap-1 rounded-[8px] border py-0.5 pr-0.5 pl-2 text-[12.5px] ${
                chip.status === 'error'
                  ? 'border-[color-mix(in_srgb,var(--warning)_55%,var(--border-muted))]'
                  : 'border-[var(--border-muted)] bg-[var(--panel-alt)]'
              }`}
              onKeyDown={(event) => {
                if ((event.key === 'Delete' || event.key === 'Backspace') && event.target instanceof HTMLButtonElement) {
                  event.preventDefault()
                  remove(chip, true)
                }
              }}
            >
              <Show when={chip.status === 'error'} fallback={
                <button
                  type="button"
                  class={`flex min-w-0 items-center gap-1.5 rounded-[5px] text-left text-[var(--text)] ${focusRing}`}
                  title={chip.status === 'ready' ? `Open ${issueChipLabel(chip)} on GitHub` : 'Loading issue…'}
                  aria-label={chip.status === 'ready'
                    ? `Attached issue ${issueChipLabel(chip)}. Press Delete to remove.`
                    : `Loading issue ${chip.reference}. Press Delete to remove.`}
                  aria-busy={chip.status === 'loading'}
                  onClick={() => {
                    const url = chip.view ? issueWebUrl(chip.view.summary.ref) : null
                    if (url) window.open(url, '_blank', 'noopener,noreferrer')
                  }}
                >
                  <Show when={chip.status === 'loading'} fallback={<span aria-hidden="true" class="text-[var(--text-muted)]">#</span>}>
                    <Spinner class="h-3.5 w-3.5 text-[var(--text-muted)]" />
                  </Show>
                  <span class="min-w-0 max-w-[22rem] truncate">{chip.status === 'ready' ? issueChipLabel(chip).replace(/^#/, '') : chip.reference}</span>
                  <Show when={issueChipImagesNote(chip)}>
                    {(note) => <span class="shrink-0 text-[11.5px] text-[var(--text-subtle)]">· {note()}</span>}
                  </Show>
                </button>
              }>
                <span class="min-w-0 max-w-[26rem] cursor-text truncate text-[var(--warning)] select-text" title={chip.error?.message}>
                  {chip.reference}: {chip.error?.message}
                </span>
                <button
                  type="button"
                  class={`shrink-0 rounded-[5px] px-1.5 text-[12px] text-[var(--text)] hover:bg-[var(--accent-hover)] ${focusRing}`}
                  onClick={() => store.issues.retry(props.pane, chip.id)}
                >Retry</button>
              </Show>
              <button
                type="button"
                class={`grid h-5 w-5 shrink-0 place-items-center rounded-full text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] ${focusRing}`}
                aria-label={`Remove ${chip.status === 'ready' ? issueChipLabel(chip) : chip.reference}`}
                title="Remove issue"
                onClick={() => remove(chip, false)}
              >
                <Icon name="close" class="h-3 w-3" />
              </button>
            </div>
          )}
        </For>
      </div>
    </Show>
  )
}

// ---- Transcript cards -------------------------------------------------------

// Expanded cards stay expanded across row remounts.
const cardOpen = new Map<string, boolean>()

/// A user message body: the user's own text (with clickable mentions) as usual,
/// each issue context block as a collapsed "Issue #123 · Title · open" card.
export function IssueAwareText(props: { body: string; class: string }) {
  const segments = createMemo(() => hasIssueBlock(props.body) ? issueSegments(props.body) : null)
  return (
    <Show when={segments()} fallback={<MentionAwareText text={props.body} class={props.class} />}>
      {(list) => (
        <div class="flex flex-col gap-2">
          <For each={list()}>
            {(segment) => segment.kind === 'text'
              ? <MentionAwareText text={segment.text} class={props.class} />
              : <IssueCard block={segment.block} />}
          </For>
        </div>
      )}
    </Show>
  )
}

function IssueCard(props: { block: IssueBlock }) {
  const key = () => `${props.block.kind}:${props.block.repository}#${props.block.number}:${props.block.content.length}`
  const [open, setOpen] = createSignal(cardOpen.get(key()) ?? false)
  const toggle = () => { const next = !open(); setOpen(next); cardOpen.set(key(), next) }
  const url = () => issueWebUrl(props.block)
  return (
    <div class="min-w-0 rounded-[8px] border border-[var(--border-muted)] bg-[color-mix(in_srgb,var(--panel-alt)_55%,transparent)]">
      <div class="flex min-w-0 items-center">
        <button
          type="button"
          class={`flex min-w-0 flex-1 cursor-pointer items-center gap-2 rounded-[8px] px-2.5 py-1.5 text-left text-[13px] select-none ${focusRing}`}
          aria-expanded={open()}
          title={open() ? 'Hide the issue text' : 'Show the issue text the agent received'}
          onClick={toggle}
        >
          <svg class="h-3.5 w-3.5 shrink-0 text-[var(--text-subtle)] transition-transform" style={{ transform: open() ? 'rotate(90deg)' : 'none' }} viewBox="0 0 24 24" aria-hidden="true">
            <path d="M9 6l6 6-6 6" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" />
          </svg>
          <span class="min-w-0 truncate">{issueCardLabel(props.block)}</span>
        </button>
        <Show when={open() && url()}>
          {(href) => (
            <a href={href()} target="_blank" rel="noopener noreferrer"
              class={`mr-2 shrink-0 rounded-[4px] text-[12px] text-[var(--md-link)] underline-offset-2 hover:underline ${focusRing}`}>Open on GitHub</a>
          )}
        </Show>
      </div>
      <Show when={open()}>
        <pre class="mx-2.5 mb-2 max-h-[50vh] cursor-text overflow-auto border-t border-[var(--border-muted)] pt-2 font-[inherit] text-[12.5px] leading-[18px] whitespace-pre-wrap break-words text-[var(--text-muted)] select-text [overflow-wrap:anywhere] scrollbar-thin">{props.block.content}</pre>
      </Show>
    </div>
  )
}

// ---- Chat header badge ------------------------------------------------------

/// `#123` per linked issue, with Open on GitHub / Attach context again / Unlink.
export function IssueBadges(props: { pane: LivePane }) {
  const links = () => store.issues.linked(props.pane)
  return (
    <For each={links()}>
      {(ref) => <IssueBadge pane={props.pane} issue={ref} own={links()[0]?.repository} />}
    </For>
  )
}

type BadgeAction = 'open' | 'attach' | 'unlink'

function IssueBadge(props: { pane: LivePane; issue: IssueRef; own?: string }) {
  const [menu, setMenu] = createSignal<{ x: number; y: number } | null>(null)
  let trigger: HTMLButtonElement | undefined
  const label = () => issueShortLabel(props.issue, props.own)
  const closeMenu = () => { setMenu(null); queueMicrotask(() => trigger?.focus()) }
  const choose = (action: BadgeAction) => {
    setMenu(null)
    if (action === 'open') {
      const url = issueWebUrl(props.issue)
      if (url) window.open(url, '_blank', 'noopener,noreferrer')
    } else if (action === 'attach') {
      store.issues.attach(props.pane, props.issue.url || `${props.issue.repository}#${props.issue.key}`, 'badge')
    } else {
      void store.issues.unlink(props.pane, props.issue)
    }
    queueMicrotask(() => trigger?.focus())
  }
  return (
    <>
      <button
        ref={(node) => { trigger = node }}
        type="button"
        class={`mono flex h-7 shrink-0 items-center rounded-[7px] border border-[var(--border-muted)] px-2 text-[11.5px] whitespace-nowrap text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] ${focusRing}`}
        title={props.issue.title ? `${label()} ${props.issue.title}` : label()}
        aria-label={`Linked ${props.issue.kind === 'pull_request' ? 'pull request' : 'issue'} ${label()}${props.issue.title ? ` ${props.issue.title}` : ''}`}
        aria-haspopup="menu"
        aria-expanded={menu() !== null}
        onMouseDown={(event) => event.stopPropagation()}
        onClick={(event) => {
          event.stopPropagation()
          if (menu()) { closeMenu(); return }
          const rect = trigger?.getBoundingClientRect()
          if (rect) setMenu({ x: rect.right, y: rect.bottom + 6 })
        }}
      >{label()}</button>
      <Show when={menu()} keyed>
        {(anchor) => <IssueBadgeMenu anchor={anchor} hasUrl={Boolean(issueWebUrl(props.issue))} onClose={closeMenu} onChoose={choose} />}
      </Show>
    </>
  )
}

function IssueBadgeMenu(props: { anchor: { x: number; y: number }; hasUrl: boolean; onClose: () => void; onChoose: (action: BadgeAction) => void }) {
  let panel: HTMLDivElement | undefined
  const width = 208
  const items: Array<{ action: BadgeAction; label: string }> = [
    { action: 'open', label: 'Open on GitHub' },
    { action: 'attach', label: 'Attach context again' },
    { action: 'unlink', label: 'Unlink' },
  ]
  const style = () => ({
    left: `${Math.max(8, Math.min(props.anchor.x - width, window.innerWidth - width - 8))}px`,
    top: `${Math.max(8, Math.min(props.anchor.y, window.innerHeight - 140))}px`,
    width: `${width}px`,
  })
  const buttons = () => [...(panel?.querySelectorAll<HTMLButtonElement>('button[role="menuitem"]:not(:disabled)') ?? [])]
  const onKeyDown = (event: KeyboardEvent) => {
    if (event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); props.onClose(); return }
    if (event.key === 'Tab') { event.preventDefault(); event.stopPropagation(); props.onClose(); return }
    if (!['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) return
    event.preventDefault()
    const list = buttons()
    if (list.length === 0) return
    const current = list.indexOf(document.activeElement as HTMLButtonElement)
    const next = event.key === 'Home' ? 0 : event.key === 'End' ? list.length - 1
      : event.key === 'ArrowDown' ? (current + 1 + list.length) % list.length : (current - 1 + list.length) % list.length
    list[next]?.focus()
  }
  createEffect(() => {
    queueMicrotask(() => buttons()[0]?.focus())
    const onResize = () => props.onClose()
    window.addEventListener('resize', onResize)
    onCleanup(() => window.removeEventListener('resize', onResize))
  })
  return (
    <Portal>
      <div class="fixed inset-0 z-50" onPointerDown={() => props.onClose()}>
        <div
          ref={(node) => { panel = node }}
          class="anim-menu fixed rounded-[10px] border border-[var(--border-muted)] bg-[var(--panel-alt)] p-1.5 shadow-[0_18px_55px_rgba(0,0,0,0.5)] outline-none"
          style={style()}
          role="menu"
          aria-label="Issue actions"
          tabIndex={-1}
          onKeyDown={onKeyDown}
          onPointerDown={(event) => event.stopPropagation()}
        >
          <For each={items}>
            {(item) => (
              <button
                type="button"
                role="menuitem"
                class="flex h-8 w-full items-center rounded-[7px] px-2.5 text-left text-[13px] text-[var(--text)] hover:bg-[var(--accent-hover)] focus:bg-[var(--accent-hover)] focus:outline-none disabled:cursor-not-allowed disabled:opacity-40"
                disabled={item.action === 'open' && !props.hasUrl}
                onClick={() => props.onChoose(item.action)}
              >{item.label}</button>
            )}
          </For>
        </div>
      </div>
    </Portal>
  )
}
