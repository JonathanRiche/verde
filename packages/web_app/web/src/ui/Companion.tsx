import { ChatFindBar, ChatFindReveal, ChatSearchButton, DRAWER_CHAT_FIND, EarlierMessagesBar, createChatFind, handleChatFindKey, mountedChatFind } from './ChatFindBar'
import {
  For, Show, createEffect, createMemo, createSignal, on, onCleanup, onMount, untrack, type JSX,
} from 'solid-js'

import {
  AUTONOMY_INFO, COMPANION_AUTONOMY, COMPANION_HARNESSES, COMPANION_SUGGESTIONS, MAX_COMPANIONS, NAME_MAX_BYTES,
  applyCompanion, cleanCompanionName, companionState, companionStatusLine, createCompanion, crewStatusPill,
  brainExtras, defaultHarness, defaultModel, diffPatch, normalizeBrainExtras, scopeSummary, suggestName,
  type Companion, type CompanionAutonomy, type CompanionScope, type PillTone,
} from '../lib/companion'
import { registerCompanionOpener } from '../lib/companion_nav'
import { call, companion } from '../lib/companion_state'
import type { ChatHost } from '../lib/connections'
import { questions } from '../lib/question_state'
import { companionPrefs } from '../lib/companion_prefs'
import {
  COLOR_SWATCHES, COMPANION_LOOKS, CUBBY_SHAPES, DEFAULT_LOOK, DEFAULT_SHAPE, LOOK_LABELS, SHAPE_LABELS,
  effectiveColor, type CompanionLook, type CubbyShape,
} from '../lib/companionLooks'
import { composerAskKeyLabel, composerAskShortcut, composerEnterShouldSubmit } from '../lib/composer_input'
import { modelOptionsFor } from '../lib/models'
import { store } from '../lib/store'
import type { LivePane, Message } from '../lib/types'
import { needsYouTotal, showNeedsYouRow, workspacesWorkingIn } from '../lib/companion_r2'
import type { CompanionState } from '../lib/companionLooks'
import { useStartedBy } from './CompanionChatBits'
import { providerLabel } from '../lib/web_actions'
import { AccessPicker, ApprovalCard, TranscriptRow, transcriptSearchBody, type AccessLevel } from './ChatPane'
import { CrewExchangeRow } from './CrewExchangeRow'
import { groupExchanges, isExchangeGroup, type ExchangeGroup } from '../lib/crew_exchange'
import { CompanionAvatar } from './CompanionAvatar'
import { ComposerSuggest, type ComposerSuggestControls } from './ComposerSuggest'
import { Icon, Spinner } from './Icons'
import { MentionComposerChips } from './MentionChips'
import { containModalFocus } from './Overlays'
import { SkillUseChips } from './SkillUseChips'
import { expandDraftMentions, mentionRefKey, type DraftChip } from '../lib/mentions'

/// Live updates arrive on the `companions` journal topic; this slow poll only
/// covers missed notifications (and daemons that do not publish the topic).
const POLL_MS = 15000
const DOCK_POLL_EVERY = 4
const CONVERSATION_WINDOW = 50

/// Machine-wide presence derived from real state only.
function usePresence() {
  const needs = () => store.needsYou().length
  const running = () => store.runningChatCount()
  return {
    needs,
    running,
    status: () => companionStatusLine({ needs: needs(), running: running() }),
    state: () => companionState({ connected: store.connected(), needs: needs(), working: running() > 0 }),
  }
}

/// Mounted once by App: keeps companions fresh (and the crew while open)
/// and renders the panel.
export function CompanionHost() {
  onCleanup(registerCompanionOpener((target) => void companion.open(target)))
  onMount(() => {
    let tick = 0
    const timer = window.setInterval(() => {
      tick += 1
      if (document.visibilityState === 'hidden' || !store.connected() || companion.unavailable()) return
      if (companion.panelOpen()) {
        void companion.refresh()
        void companion.refreshCrew()
      } else if (tick % DOCK_POLL_EVERY === 0) {
        void companion.refresh()
      }
    }, POLL_MS)
    onCleanup(() => window.clearInterval(timer))
  })
  createEffect(on(store.connected, (connected) => {
    if (connected) void companion.refresh()
  }))
  return (
    <Show when={companion.panelOpen()}>
      <CompanionPanel />
    </Show>
  )
}

/// Always-reachable entry point. `sidebar` sits above the sidebar footer,
/// `floating` covers the hidden-sidebar desktop layout, `icon` is the
/// compact mobile top-bar button.
export function CompanionDock(props: { variant: 'sidebar' | 'floating' | 'icon' }) {
  const presence = usePresence()
  const current = () => companion.active()
  const name = () => current()?.name ?? 'Companion'
  const status = () => (current() ? presence.status() : 'Meet your companion')
  const label = () => `Open ${name()}: ${status()}`
  const avatar = (size: string) => (
    <CompanionAvatar
      look={current()?.look ?? DEFAULT_LOOK}
      shape={current()?.shape}
      color={current()?.color}
      state={presence.state()}
      class={size}
    />
  )
  const badge = () => (
    <Show when={presence.needs() > 0}>
      <span class="grid h-[18px] min-w-[18px] place-items-center rounded-full bg-[var(--warning)] px-1 text-[10px] font-semibold text-black" aria-hidden="true">
        {presence.needs()}
      </span>
    </Show>
  )
  return (
    <Show when={!companion.unavailable()}>
      <Show
        when={props.variant !== 'icon'}
        fallback={
          <button
            type="button"
            class="relative grid h-10 w-10 place-items-center rounded-[8px] hover:bg-[var(--accent-hover)] focus-visible:outline-2 focus-visible:outline-[var(--accent)]"
            aria-label={label()}
            aria-haspopup="dialog"
            aria-expanded={companion.panelOpen()}
            onClick={() => void companion.open()}
          >
            {avatar('h-7 w-7')}
            <span class="absolute -top-0.5 -right-0.5">{badge()}</span>
          </button>
        }
      >
        <button
          type="button"
          class={`flex min-w-0 items-center gap-2.5 rounded-[10px] border border-[var(--border-muted)] text-left hover:bg-[var(--accent-hover)] focus-visible:outline-2 focus-visible:outline-[var(--accent)] ${
            props.variant === 'floating'
              ? 'absolute bottom-3 left-14 z-20 hidden max-w-[16rem] bg-[var(--panel)] py-1.5 pr-3 pl-2 shadow-[0_6px_20px_rgba(0,0,0,0.35)] lg:flex'
              : 'w-full bg-[var(--panel-alt)] px-2.5 py-2'
          }`}
          aria-label={label()}
          aria-haspopup="dialog"
          aria-expanded={companion.panelOpen()}
          onClick={() => {
            store.setDrawerOpen(false)
            void companion.open()
          }}
        >
          {avatar('h-9 w-9')}
          <span class="min-w-0 flex-1">
            <span class="block truncate text-[13px] font-medium text-[var(--text)]">{name()}</span>
            <span class={`block truncate text-[11.5px] ${presence.needs() > 0 ? 'text-[var(--warning)]' : 'text-[var(--text-subtle)]'}`}>
              {status()}
            </span>
          </span>
          {badge()}
        </button>
      </Show>
    </Show>
  )
}

/// Per-companion avatar state for lists: needs you, live crew, or idle.
export function companionRowState(row: Companion): CompanionState {
  if (!store.connected()) return 'blocked'
  if (row.needs_you > 0) return 'waiting'
  return workspacesWorkingIn(companion.crewIndex(), row.id).length > 0 ? 'working' : 'idle'
}

const [sectionOpen, setSectionOpen] = createSignal(true)

/// Sidebar top (Revision R2.2): the "Needs you" row and the COMPANIONS section.
/// The section stands in for the `verde-companions` workspace, which gets no
/// row of its own. Hidden with the "Show Companions in sidebar" pref.
export function CompanionsSidebarSection() {
  const companions = () => companion.companions()
  // Open questions include human decisions (also counted in a companion's
  // `needs_you`), so take the larger total rather than double-counting.
  const needsTotal = () => Math.max(needsYouTotal(store.needsYou().length, companions()), store.needsYou().length + questions.cards().length)
  const selected = (id: string) => companion.mainView() === 'companion' && companion.active()?.id === id
  const go = (run: () => void) => {
    store.setDrawerOpen(false)
    run()
  }
  return (
    <div class="companion-ui">
      <Show when={showNeedsYouRow(needsTotal())}>
        <button
          type="button"
          class={`mb-1.5 flex h-10 w-full min-w-0 items-center gap-2.5 rounded-[7px] px-2 text-left lg:h-[32px] ${
            companion.mainView() === 'needs' ? 'bg-[var(--accent-row)]' : 'hover:bg-[var(--accent-hover)]'
          }`}
          aria-label={`Needs you: ${needsTotal()}`}
          onClick={() => go(() => void companion.openMain('needs'))}
        >
          <span class="h-2 w-2 shrink-0 rounded-full bg-[var(--warning)]" aria-hidden="true" />
          <span class="min-w-0 flex-1 truncate text-[14px] font-semibold text-[var(--text)] lg:text-[13px]">Needs you</span>
          <span class="grid h-[18px] min-w-[18px] place-items-center rounded-full bg-[var(--warning)] px-1 text-[10px] font-semibold text-black" aria-hidden="true">{needsTotal()}</span>
        </button>
      </Show>

      <div class="rounded-[9px] bg-[color-mix(in_srgb,var(--accent)_6%,transparent)] px-1 pb-1">
        <div class="flex h-8 items-center gap-1">
          <button
            type="button"
            class="flex h-8 min-w-0 flex-1 items-center gap-1.5 rounded-[6px] px-1.5 text-left text-[11px] font-semibold tracking-wide text-[var(--text-subtle)] hover:text-[var(--text)]"
            aria-expanded={sectionOpen()}
            onClick={() => setSectionOpen((open) => !open)}
          >
            <Icon name="chevron" class={`h-3 w-3 transition-transform ${sectionOpen() ? 'rotate-90' : ''}`} />
            <span aria-hidden="true">⌂</span> COMPANIONS
          </button>
          <button
            type="button"
            class="grid h-7 w-7 place-items-center rounded-[6px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] disabled:cursor-default disabled:opacity-40"
            aria-label="New companion"
            title={companions().length >= MAX_COMPANIONS ? `Up to ${MAX_COMPANIONS} companions` : 'New companion'}
            disabled={companions().length >= MAX_COMPANIONS}
            onClick={() => go(() => void companion.open('create'))}
          >
            <Icon name="plus" class="h-4 w-4" />
          </button>
        </div>
        <Show when={sectionOpen()}>
          <Show
            when={companions().length > 0}
            fallback={
              <button
                type="button"
                class="flex h-10 w-full items-center gap-2.5 rounded-[7px] px-2 text-left text-[13px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] lg:h-[34px]"
                onClick={() => go(() => void companion.open('create'))}
              >
                <CompanionAvatar look={DEFAULT_LOOK} state="idle" class="h-6 w-6" decorations={false} />
                <span class="min-w-0 flex-1 truncate">Create your first companion</span>
                <Icon name="plus" class="h-4 w-4 text-[var(--text-subtle)]" />
              </button>
            }
          >
            <ul class="flex flex-col">
              <For each={companions()}>
                {(row) => {
                  const ws = () => workspacesWorkingIn(companion.crewIndex(), row.id).length
                  return (
                    <li>
                      <button
                        type="button"
                        class={`flex h-10 w-full min-w-0 items-center gap-2.5 rounded-[7px] px-2 text-left lg:h-[34px] ${
                          selected(row.id) ? 'bg-[var(--accent-row)]' : 'hover:bg-[var(--accent-hover)]'
                        }`}
                        aria-current={selected(row.id) ? 'page' : undefined}
                        aria-label={`${row.name}${row.lead ? ', lead' : ''}${row.needs_you > 0 ? `, ${row.needs_you} need you` : ws() > 0 ? `, working in ${ws()} workspaces` : ', idle'}`}
                        onClick={() => go(() => void companion.openMain('companion', row.id))}
                      >
                        <CompanionAvatar look={row.look} shape={row.shape} color={row.color} state={companionRowState(row)} class="h-6 w-6" decorations={false} />
                        <span class="min-w-0 flex-1 truncate text-[14px] text-[var(--text)] lg:text-[13px]">
                          {row.name}
                          <Show when={row.lead}><span class="ml-1 text-[var(--text-subtle)]" aria-hidden="true">★</span></Show>
                        </span>
                        <Show
                          when={row.needs_you > 0}
                          fallback={<span class={`shrink-0 text-[11.5px] ${row.setup_state === 'pending' ? 'text-[var(--accent)]' : 'text-[var(--text-subtle)]'}`} title={row.setup_state === 'pending' ? `Setting up · ${row.name} is getting to know you` : undefined}>{row.setup_state === 'pending' ? 'setting up' : ws() > 0 ? `${ws()} ws` : 'idle'}</span>}
                        >
                          <span class="grid h-[18px] min-w-[18px] place-items-center rounded-full bg-[var(--warning)] px-1 text-[10px] font-semibold text-black" aria-hidden="true">{row.needs_you}</span>
                        </Show>
                      </button>
                    </li>
                  )
                }}
              </For>
            </ul>
          </Show>
        </Show>
      </div>
    </div>
  )
}

/// Small "<avatar> Name" tag on chats a companion started (sidebar rows).
export function CompanionTag(props: { pane: LivePane }) {
  const owner = useStartedBy(() => props.pane)
  return (
    <Show when={owner()}>
      {(row) => (
        <span class="flex max-w-[6.5rem] shrink-0 items-center gap-1 truncate rounded-full bg-[var(--panel-alt)] py-0.5 pr-1.5 pl-0.5 text-[10.5px] text-[var(--text-muted)]" title={`Started by ${row().name}`}>
          <CompanionAvatar look={row().look} shape={row().shape} color={row().color} state="idle" class="h-3 w-3" decorations={false} />
          <span class="truncate">{row().name}</span>
        </span>
      )}
    </Show>
  )
}

const PILL_CLASS: Record<PillTone, string> = {
  accent: 'bg-[var(--accent-wash)] text-[var(--accent)]',
  warning: 'bg-[color-mix(in_srgb,var(--warning)_18%,transparent)] text-[var(--warning)]',
  danger: 'bg-[color-mix(in_srgb,var(--danger)_18%,transparent)] text-[var(--danger)]',
  done: 'bg-[var(--panel-muted)] text-[var(--text-muted)]',
  muted: 'bg-[var(--panel-alt)] text-[var(--text-subtle)]',
}

function StatusPill(props: { status: string }) {
  const pill = () => crewStatusPill(props.status)
  return (
    <span class={`shrink-0 whitespace-nowrap rounded-full px-2 py-0.5 text-[11px] font-medium ${PILL_CLASS[pill().tone]}`}>
      {pill().label}
    </span>
  )
}

/// A companion brain as the composer's thread settings.
export function threadBrain(provider: string, model: string, effort: string, speed: string) {
  const fast = brainExtras(provider, model, store.providerModels(provider)).fast
  return {
    provider, model_ref: model, reasoning_effort: effort || null,
    ...(fast ? { fast_mode: speed === 'fast' ? 'on' : 'off' } : {}),
  }
}

/// The harness's model catalog: the composer's live list, else the static one.
const modelCatalog = (provider: string) => store.providerModels(provider) ?? modelOptionsFor(provider)
/// The harness to preselect: the default new-chat provider, else Claude.
const preferredHarness = () => defaultHarness(store.workspace()?.provider)

function brainLabel(provider: string | null | undefined, model: string | null | undefined): string {
  const harness = defaultHarness(provider)
  const options = modelCatalog(harness)
  const value = model || defaultModel(harness, store.providerModels(harness))
  const modelName = options.find((row) => row.value === value)?.label ?? value
  return modelName ? `${providerLabel(harness)} · ${modelName}` : providerLabel(harness)
}

const workspaceLabel = (id: string) => store.workspaces().find((row) => row.workspace_id === id)?.label

function CompanionPanel() {
  let panel: HTMLElement | undefined
  let field: HTMLTextAreaElement | undefined
  containModalFocus(companion.panelOpen, () => panel, () => (companion.view() === 'chat' ? field : undefined))
  const presence = usePresence()
  const current = () => companion.active()
  const companions = () => companion.companions()
  const pane = () => store.companionPane()
  const brain = () => {
    const live = pane()
    return live ? brainLabel(live.provider, live.model) : brainLabel(current()?.provider, current()?.model)
  }
  const ownThread = (workspace_id: string, thread_id: string) =>
    companion.threadWorkspace(current()) === workspace_id && current()?.thread_id === thread_id
  const needs = createMemo(() => store.needsYou().filter((row) => !ownThread(row.workspace_id, row.local_thread_id)))
  const full = () => companions().length >= MAX_COMPANIONS

  const openChat = async (workspace_id: string, thread_id: string, host?: ChatHost | null) => {
    const opened = await store.openChat(workspace_id, thread_id, host)
    if (opened && store.compact()) companion.close()
  }
  const back = () => {
    if (companion.view() !== 'chat' && companions().length > 0) companion.setView('chat')
    else companion.close()
  }

  return (
    <div
      class="anim-fade absolute inset-0 z-40 flex justify-end bg-black/45"
      onClick={() => companion.close()}
    >
      <section
        ref={(node) => { panel = node }}
        role="dialog"
        aria-modal="true"
        data-companion-drawer
        aria-label={companion.view() === 'create' ? 'New companion' : `Companion ${current()?.name ?? ''}`.trim()}
        tabindex="-1"
        class="companion-ui anim-menu flex h-full w-full flex-col border-l border-[var(--border-muted)] bg-[var(--panel)] pt-[var(--safe-top)] pb-[var(--safe-bottom)] shadow-[-8px_0_40px_rgba(0,0,0,0.45)] sm:w-[min(480px,100vw)]"
        onClick={(event) => event.stopPropagation()}
        onKeyDown={(event) => {
          const innerLayer = event.target instanceof Element && event.target.closest('[role="dialog"], [role="menu"]')
          if (companion.view() === 'chat' && innerLayer === event.currentTarget &&
            handleChatFindKey(event, mountedChatFind(DRAWER_CHAT_FIND))) return
          if (event.key !== 'Escape' || event.isComposing) return
          event.preventDefault()
          event.stopPropagation()
          back()
        }}
      >
        <header class="flex shrink-0 items-center gap-3 border-b border-[var(--border-muted)] px-4 py-3">
          <Show
            when={companion.view() !== 'create' && current()}
            fallback={<h2 class="min-w-0 flex-1 truncate text-[16px] font-semibold">New companion</h2>}
          >
            {(row) => (
              <>
                <CompanionAvatar look={row().look} shape={row().shape} color={row().color} state={presence.state()} class="h-12 w-12" />
                <div class="min-w-0 flex-1">
                  <h2 class="truncate text-[16px] font-semibold">{row().name}</h2>
                  <Show
                    when={row().setup_state === 'pending'}
                    fallback={<p class="truncate text-[12px] text-[var(--text-subtle)]" title="Brain">{brain()}</p>}
                  >
                    <p class="truncate text-[12px] text-[var(--accent)]" role="status">Setting up · {row().name} is getting to know you</p>
                  </Show>
                </div>
              </>
            )}
          </Show>
          <Show when={companion.view() === 'chat'}>
            <button
              type="button"
              class="grid h-10 w-10 place-items-center rounded-[7px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] disabled:cursor-default disabled:opacity-40 lg:h-8 lg:w-8"
              aria-label="New companion"
              title={full() ? `Up to ${MAX_COMPANIONS} companions` : 'New companion'}
              disabled={companion.saving() || full()}
              onClick={() => companion.setView('create')}
            >
              <Icon name="plus" class="h-[18px] w-[18px]" />
            </button>
            <Show when={current()}>
              <button
                type="button"
                class="flex h-10 shrink-0 items-center gap-1 rounded-[7px] border border-[var(--border-muted)] px-2 text-[12px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] lg:h-8"
                title="Open the full companion view"
                onClick={() => void companion.openMain('companion')}
              >
                Open full view <span aria-hidden="true">↗</span>
              </button>
              <button
                type="button"
                class="grid h-10 w-10 place-items-center rounded-[7px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] lg:h-8 lg:w-8"
                aria-label={`Edit ${current()?.name ?? 'companion'}`}
                title="Edit"
                onClick={() => companion.setView('edit')}
              >
                <Icon name="settings" class="h-4 w-4" />
              </button>
            </Show>
          </Show>
          <Show when={companion.view() === 'chat'}>
            <ChatSearchButton disabled={!pane()?.thread_id} onClick={button => mountedChatFind(DRAWER_CHAT_FIND)?.show(button)} />
          </Show>
          <button
            type="button"
            class="grid h-10 w-10 place-items-center rounded-[7px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] lg:h-8 lg:w-8"
            aria-label="Close companion"
            onClick={() => companion.close()}
          >
            <Icon name="close" class="h-4 w-4" />
          </button>
        </header>

        <Show when={companion.view() === 'chat' && companions().length > 1}>
          <div class="flex shrink-0 gap-1.5 overflow-x-auto border-b border-[var(--border-muted)] px-4 py-2 scrollbar-thin" role="group" aria-label="Switch companion">
            <For each={companions()}>
              {(row) => (
                <button
                  type="button"
                  class={`flex shrink-0 items-center gap-1.5 rounded-full border py-1 pr-3 pl-1.5 text-[12px] ${
                    row.id === current()?.id
                      ? 'border-[var(--accent)] bg-[var(--accent-wash)] text-[var(--text)]'
                      : 'border-[var(--border-muted)] text-[var(--text-muted)] hover:bg-[var(--accent-hover)]'
                  }`}
                  aria-pressed={row.id === current()?.id}
                  disabled={companion.saving()}
                  onClick={() => void companion.select(row.id)}
                >
                  <CompanionAvatar look={row.look} shape={row.shape} color={row.color} state="idle" class="h-5 w-5" decorations={false} />
                  {row.name}
                </button>
              )}
            </For>
          </div>
        </Show>

        <Show when={companion.loadError() && !companion.snapshot()}>
          <div class="flex shrink-0 items-center gap-2 px-4 py-3 text-[13px] text-[var(--warning)]" role="alert">
            <span class="min-w-0 flex-1 select-text">{companion.loadError()}</span>
            <button type="button" class="rounded-[7px] border border-[var(--border-muted)] px-2.5 py-1 text-[12px] text-[var(--text)] hover:bg-[var(--accent-hover)]" onClick={() => void companion.refresh()}>
              Retry
            </button>
          </div>
        </Show>

        <Show when={companion.view() === 'create'}>
          <CompanionCreate onDone={() => companion.setView('chat')} onCancel={back} />
        </Show>
        <Show when={companion.view() === 'edit'}>
          <Show when={current()?.id} keyed>{(_id) => <CompanionEdit companion={current()!} />}</Show>
        </Show>
        <Show when={companion.view() === 'chat'}>
          <Show when={needs().length > 0 || companion.crew().length > 0}>
            <div class="max-h-[38%] shrink-0 overflow-y-auto border-b border-[var(--border-muted)] px-4 py-2 scrollbar-thin">
              <Show when={needs().length > 0}>
                <h3 class="py-1 text-[11px] font-semibold tracking-wide text-[var(--warning)]">NEEDS YOU</h3>
                <ul class="flex flex-col gap-1">
                  <For each={needs()}>
                    {(row) => (
                      <li>
                        <button
                          type="button"
                          class="flex w-full min-w-0 items-center gap-2 rounded-[7px] px-2 py-1.5 text-left hover:bg-[var(--accent-hover)]"
                          onClick={() => void openChat(row.workspace_id, row.local_thread_id)}
                        >
                          <span class="cmd-dot-pulse h-2 w-2 shrink-0 rounded-full bg-[var(--warning)]" aria-hidden="true" />
                          <span class="min-w-0 flex-1">
                            <span class="block truncate text-[13px]">{row.title}</span>
                            <span class="block truncate text-[11.5px] text-[var(--text-subtle)]">{row.workspace_label} · {row.approval_title}</span>
                          </span>
                          <StatusPill status="waiting_approval" />
                        </button>
                      </li>
                    )}
                  </For>
                </ul>
              </Show>
              <Show when={companion.crew().length > 0}>
                <h3 class="py-1 text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]">CREW</h3>
                <ul class="flex flex-col gap-1">
                  <For each={companion.crew()}>
                    {(link) => (
                      <li>
                        <button
                          type="button"
                          class="flex w-full min-w-0 items-center gap-2 rounded-[7px] px-2 py-1.5 text-left hover:bg-[var(--accent-hover)]"
                          title={link.summary || link.title}
                          onClick={() => void openChat(link.workspace_id, link.local_thread_id, link.host)}
                        >
                          <span class="min-w-0 flex-1">
                            <span class="block truncate text-[13px]">{link.title}</span>
                            <span class="block truncate text-[11.5px] text-[var(--text-subtle)]">
                              {store.remoteHostName(link.host) ?? workspaceLabel(link.workspace_id) ?? link.workspace_id}
                              {link.provider ? ` · ${providerLabel(link.provider)}` : ''}
                              {link.summary ? ` · ${link.summary}` : ''}
                            </span>
                          </span>
                          <StatusPill status={link.status} />
                        </button>
                      </li>
                    )}
                  </For>
                </ul>
              </Show>
            </div>
          </Show>
          <Conversation fieldRef={(node) => { field = node }} />
        </Show>
      </section>
    </div>
  )
}

function Conversation(props: { fieldRef: (node: HTMLTextAreaElement) => void }) {
  let scroller: HTMLDivElement | undefined
  let field: HTMLTextAreaElement | undefined
  const current = () => companion.active()
  const pane = () => store.companionPane()
  const [draft, setDraft] = createSignal('')
  const [mentionChips, setMentionChips] = createSignal<DraftChip[]>([])
  const [suggestions, setSuggestions] = createSignal<ComposerSuggestControls>()
  const [caret, setCaret] = createSignal(0)
  const [composing, setComposing] = createSignal(false)
  const [busy, setBusy] = createSignal(false)
  const [limit, setLimit] = createSignal(CONVERSATION_WINDOW)
  const coarse = typeof window !== 'undefined' && window.matchMedia?.('(pointer: coarse)').matches
  const updateCaret = () => { if (field) setCaret(field.selectionStart) }
  const addChip = (chip: DraftChip) => {
    const key = mentionRefKey(chip.ref)
    setMentionChips((prev) => (prev.some((row) => mentionRefKey(row.ref) === key) ? prev : [...prev, chip]))
  }
  const removeChip = (chip: DraftChip) => {
    const key = mentionRefKey(chip.ref)
    setMentionChips((prev) => prev.filter((row) => mentionRefKey(row.ref) !== key))
  }
  createEffect(on(() => current()?.id, () => {
    setMentionChips([])
    suggestions()?.close()
  }, { defer: true }))

  createEffect(() => {
    const live = pane()
    if (live) store.ensureTranscript(live)
  })
  const transcript = () => {
    const live = pane()
    return live ? store.transcriptState(live) : null
  }
  const messages = createMemo<Message[]>(() => {
    const live = pane()
    if (!live) return []
    return store.transcriptMessagesFor(live).filter(row => !row.author.startsWith('__verde_'))
  })
  const entries = createMemo(() => groupExchanges(messages(), transcript()?.detached ? null : store.liveExchange(pane())))
  const exchanges = createMemo(() => new Map(entries().filter(isExchangeGroup).map((group): [string, ExchangeGroup] => [group.id, group])))
  // Exchange rows are listed by a lasting reference: new rows must not remount
  // (and so reset the focus or selection in) an open one.
  const exchangeRefs = new Map<string, { exchange_id: string }>()
  const visible = createMemo(() => entries().slice(-limit()).map((entry) => {
    if (!isExchangeGroup(entry)) return entry
    const ref = exchangeRefs.get(entry.id) ?? { exchange_id: entry.id }
    exchangeRefs.set(entry.id, ref)
    return ref
  }))
  const hasThread = () => Boolean(current()?.thread_id)
  const empty = () => messages().length === 0 && (!hasThread() || Boolean(transcript()?.loaded))
  const missing = () => hasThread() && !pane()
  const working = () => store.paneWorking(pane())
  // Mid-task Ask: the daemon answers inline without stopping the turn. It
  // carries text only, so mention chips turn it off (the store says why).
  const askAvailable = () => {
    const live = pane()
    return working() && !!live && store.canAskWhileRunning(live)
  }
  const canAsk = () => askAvailable() && mentionChips().length === 0
  const askKey = composerAskKeyLabel(navigator.platform)

  // Stay pinned to the newest message unless the user scrolled up.
  let pinned = true
  let scrollIntent = false
  const find = createChatFind({
    key: () => DRAWER_CHAT_FIND, pane, scroller: () => scroller, bodyFor: transcriptSearchBody,
    unpin: () => { pinned = false },
    mount: id => {
      const index = entries().findIndex(entry => isExchangeGroup(entry)
        ? entry.items.some(row => row.message_id === id) : entry.message_id === id)
      if (index >= 0) setLimit(limit => Math.max(limit, entries().length - index))
    },
  })
  const latest = () => { const live = pane(); if (live) store.latestTranscript(live) }
  const chatLatestEpoch = createMemo(() => transcript()?.latestEpoch)
  createEffect(on(chatLatestEpoch, () => {
    pinned = true
    setLimit(CONVERSATION_WINDOW)
    queueMicrotask(() => { if (scroller) scroller.scrollTop = scroller.scrollHeight })
  }, { defer: true }))
  createEffect(on(() => [visible().length, messages().at(-1)?.body.length], () => {
    queueMicrotask(() => {
      if (scroller && pinned && !transcript()?.detached) scroller.scrollTop = scroller.scrollHeight
    })
  }))

  const showEarlier = async () => {
    pinned = false
    if (entries().length > limit()) {
      const node = scroller
      const distance = node ? node.scrollHeight - node.scrollTop : 0
      setLimit((value) => value + CONVERSATION_WINDOW)
      queueMicrotask(() => { if (node) node.scrollTop = node.scrollHeight - distance })
      return
    }
    const live = pane()
    if (live && transcript()?.hasOlder) {
      const node = scroller
      const distance = node ? node.scrollHeight - node.scrollTop : 0
      await store.loadOlderTranscript(live)
      if (pane()?.thread_id !== live.thread_id) return
      setLimit(value => value + CONVERSATION_WINDOW)
      if (node) node.scrollTop = node.scrollHeight - distance
    }
  }

  const showNewer = async () => {
    const live = pane()
    if (!live || transcript()?.loadingNewer) return
    const before = scroller?.scrollTop
    const epoch = transcript()?.latestEpoch
    const hidden = Math.max(0, entries().length - limit())
    setLimit(value => value + CONVERSATION_WINDOW)
    await store.loadNewerTranscript(live)
    if (pane()?.thread_id !== live.thread_id || transcript()?.latestEpoch !== epoch) return
    setLimit(value => Math.max(value, entries().length - hidden))
    if (scroller && before != null) scroller.scrollTop = before
  }

  /// The daemon creates each companion's thread with the companion, so a send
  /// only waits for that thread to appear in the projection.
  const submit = async (text: string, useChips = false) => {
    const chips = useChips ? [...mentionChips()] : []
    const expanded = chips.length > 0 ? expandDraftMentions(text, chips) : text
    const value = expanded.trim()
    if (!value || busy()) return
    setBusy(true)
    suggestions()?.close()
    try {
      const live = pane()
      if (!live) {
        store.setNotice(current()?.thread_id
          ? 'Still loading this conversation; try again in a moment.'
          : 'This companion has no conversation yet; try again in a moment.')
        void companion.refresh()
        return
      }
      pinned = true
      const accepted = await store.sendPromptTo(live, value)
      if (accepted && (!useChips || draft() === text)) {
        if (useChips) {
          setDraft('')
          setMentionChips([])
          setCaret(0)
          if (field) field.value = ''
        } else if (draft().trim() === value) {
          setDraft('')
          if (field) field.value = ''
        }
      }
    } finally {
      setBusy(false)
    }
  }

  const ask = async () => {
    const live = pane()
    const text = draft()
    if (!live || busy() || store.sending() || !text.trim()) return
    suggestions()?.close()
    setBusy(true)
    try {
      pinned = true
      const accepted = await store.askWhileRunning(live, text.trim(), mentionChips().length > 0)
      if (accepted && draft() === text) {
        setDraft('')
        setCaret(0)
        if (field) field.value = ''
      }
    } finally {
      setBusy(false)
    }
  }

  return (
    <>
      <ChatFindBar find={find} />
      <Show when={transcript()?.detached}><EarlierMessagesBar onLatest={latest} /></Show>
      <ChatFindReveal value={find}>
      <div
        ref={(node) => { scroller = node }}
        class="min-h-0 flex-1 overflow-y-auto px-4 py-3 scrollbar-thin [overflow-anchor:none]"
        data-chat-scroller
        onWheel={() => { scrollIntent = true }}
        onTouchMove={() => { scrollIntent = true }}
        onKeyDown={event => {
          if (['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End'].includes(event.key)) scrollIntent = true
        }}
        tabindex="0"
        aria-label="Conversation"
        onScroll={() => {
          if (!scroller) return
          const distance = scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight
          pinned = !transcript()?.detached && distance < 96
          if (!scrollIntent) return
          scrollIntent = false
          if (transcript()?.detached && scroller.scrollTop < 120 && transcript()?.hasOlder) void showEarlier()
          else if (transcript()?.detached && distance < 120) void showNewer()
        }}
      >
        <Show when={!missing()} fallback={
          <div class="px-2 py-10 text-center text-[13px] text-[var(--text-muted)]" role="status">
            <p>Looking for this conversation…</p>
            <button
              type="button"
              class="mt-3 rounded-full bg-[var(--panel-alt)] px-3 py-1.5 text-[12.5px] hover:bg-[var(--accent-hover)]"
              onClick={() => void companion.refresh()}
            >
              Check again
            </button>
            <button
              type="button"
              class="mt-3 ml-2 rounded-full bg-[var(--panel-alt)] px-3 py-1.5 text-[12.5px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40"
              disabled={companion.saving() || !current()}
              onClick={() => { const id = current()?.id; if (id) void companion.startNewConversation(id) }}
            >
              Start a new conversation
            </button>
          </div>
        }>
          <Show when={!empty()} fallback={
            <div class="flex flex-col items-center px-2 py-8 text-center">
              <CompanionAvatar
                look={current()?.look ?? DEFAULT_LOOK}
                shape={current()?.shape}
                color={current()?.color}
                state="idle"
                class="h-20 w-20"
              />
              <p class="mt-3 select-text text-[17px] font-semibold">Hi, I'm {current()?.name ?? 'your companion'}.</p>
              <p class="mt-1 select-text text-[12.5px] text-[var(--text-muted)]">
                {AUTONOMY_INFO[current()?.autonomy ?? 'steady'].label} · {AUTONOMY_INFO[current()?.autonomy ?? 'steady'].detail}
              </p>
              <div class="mt-5 flex w-full flex-col gap-2">
                <For each={COMPANION_SUGGESTIONS}>
                  {(suggestion) => (
                    <button
                      type="button"
                      class="w-full rounded-[10px] border border-[var(--border-muted)] px-3 py-2.5 text-left text-[13px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-50"
                      disabled={busy() || !current()}
                      onClick={() => void submit(suggestion)}
                    >
                      {suggestion}
                    </button>
                  )}
                </For>
              </div>
            </div>
          }>
            <div class="flex flex-col gap-3">
              <Show when={entries().length > limit() || transcript()?.hasOlder}>
                <button
                  type="button"
                  class="mx-auto rounded-full bg-[var(--panel-alt)] px-3 py-1.5 text-[12px] text-[var(--text-muted)] hover:text-[var(--text)]"
                  disabled={transcript()?.loadingOlder}
                  onClick={() => void showEarlier()}
                >
                  {transcript()?.loadingOlder ? 'Loading earlier messages…' : 'Show earlier messages'}
                </button>
              </Show>
              <Show when={pane()}>
                {(live) => (
                  <For each={visible()}>
                    {(message) => ('exchange_id' in message
                      ? <Show when={exchanges().get(message.exchange_id)}>{(group) => <CrewExchangeRow group={group()} pane={live()} />}</Show>
                      : <div class="min-w-0" data-transcript-item={`r:${message.message_id}`}>
                        <TranscriptRow message={message} pane={live()} />
                        <Show when={message.skill_uses?.length}><SkillUseChips messages={[message]} pane={live()} /></Show>
                      </div>
                    )}
                  </For>
                )}
              </Show>
              <Show when={transcript()?.detached}>
                <button type="button" class="chat-find-page" disabled={transcript()?.loadingNewer} onClick={() => void showNewer()}>
                  {transcript()?.loadingNewer ? 'Loading newer messages…' : transcript()?.newerError ? 'Retry newer messages' : 'Show newer messages'}
                </button>
              </Show>
              <Show when={transcript() && !transcript()!.loaded && messages().length === 0}>
                <p class="text-center text-[12px] text-[var(--text-muted)]" role="status">
                  {transcript()?.error ? 'Could not load this conversation.' : 'Loading conversation…'}
                </p>
              </Show>
            </div>
          </Show>
        </Show>
      </div>
      </ChatFindReveal>
      <Show when={pane()}>{(live) => <ApprovalCard pane={live()} />}</Show>
      <form
        class="relative flex shrink-0 flex-col border-t border-[var(--border-muted)] px-3 py-2.5"
        onSubmit={(event) => {
          event.preventDefault()
          void submit(draft(), true)
        }}
      >
        <ComposerSuggest
          pane={pane()}
          allowSlash={false}
          draft={draft()}
          caret={caret()}
          composing={composing()}
          controls={setSuggestions}
          accept={(replacement) => {
            setDraft(replacement.draft)
            setCaret(replacement.caret)
            if (replacement.chip) addChip(replacement.chip)
            if (field) {
              field.value = replacement.draft
              field.setSelectionRange(replacement.caret, replacement.caret)
            }
          }}
        />
        <MentionComposerChips chips={mentionChips()} onRemove={removeChip} />
        <div class="flex items-end gap-2">
          <label class="sr-only" for="companion-composer">Message {current()?.name ?? 'your companion'}</label>
          <textarea
            id="companion-composer"
            ref={(node) => { field = node; props.fieldRef(node) }}
            rows={2}
            class="max-h-40 min-h-[44px] min-w-0 flex-1 resize-none rounded-[var(--radius-composer)] border border-[var(--border-muted)] bg-[var(--chat-black)] px-3 py-2 text-[14px] text-[var(--text)] outline-none placeholder:text-[var(--text-subtle)] focus:border-[var(--accent)]"
            placeholder={`Ask ${current()?.name ?? 'your companion'} to orchestrate…`}
            aria-autocomplete="list"
            aria-controls={suggestions()?.listId}
            aria-expanded={suggestions()?.expanded() ?? false}
            aria-activedescendant={suggestions()?.activeId()}
            value={draft()}
            disabled={!current()}
            onInput={(event) => {
              const live = pane()
              if (live && !event.currentTarget.value) store.forgetUnconfirmedSend(live, 'panel')
              setDraft(event.currentTarget.value); setCaret(event.currentTarget.selectionStart)
            }}
            onClick={updateCaret}
            onSelect={updateCaret}
            onCompositionStart={() => setComposing(true)}
            onCompositionEnd={() => { setComposing(false); updateCaret() }}
            onBlur={() => suggestions()?.close()}
            onKeyDown={(event) => {
              if (!composing() && suggestions()?.keydown(event)) {
                event.stopPropagation()
                return
              }
              if (!composing() && askAvailable() && composerAskShortcut(event)) {
                event.preventDefault()
                if (!event.repeat) void ask()
                return
              }
              if (composerEnterShouldSubmit(event, { compact: store.compact(), coarsePointer: Boolean(coarse) })) {
                event.preventDefault()
                void submit(draft(), true)
              }
            }}
          />
          <Show when={canAsk() && draft().trim()}>
            <button
              type="button"
              class="h-11 shrink-0 cursor-pointer rounded-full bg-[var(--panel-alt)] px-4 text-[13px] text-[var(--accent)] focus-visible:outline-2 disabled:cursor-default disabled:opacity-35"
              disabled={busy() || store.sending()}
              onClick={() => void ask()}
              title={`Ask without stopping the task (${askKey})`}
              aria-keyshortcuts="Control+Enter Meta+Enter"
            >Ask</button>
          </Show>
          <Show
            when={working() && !draft().trim() && mentionChips().length === 0}
            fallback={
              <button
                type="submit"
                class="grid h-11 w-11 shrink-0 place-items-center rounded-full bg-[var(--accent)] text-black disabled:cursor-default disabled:opacity-40"
                aria-label={working() ? 'Queue follow-up' : 'Send'}
                disabled={busy() || (!draft().trim() && mentionChips().length === 0) || !current()}
              >
                <Show when={busy()} fallback={<Icon name="send" class="h-5 w-5" />}>
                  <Spinner class="h-4 w-4" />
                </Show>
              </button>
            }
          >
            <button
              type="button"
              class="composer-stop grid h-11 w-11 shrink-0 place-items-center rounded-full border border-[var(--border-muted)] text-[var(--text)] hover:bg-[var(--accent-hover)]"
              aria-label="Stop"
              onClick={() => void store.stopTurn(pane())}
            >
              <span class="h-3 w-3 rounded-[2px] bg-current" aria-hidden="true" />
            </button>
          </Show>
        </div>
        <Show when={pane()}>{(live) => <PanelAccess pane={live()} />}</Show>
        <Show when={canAsk()}>
          <p class="mt-1.5 text-[11.5px] text-[var(--text-muted)]">{askKey} to ask while work continues</p>
        </Show>
      </form>
    </>
  )
}

/// The conversation's access level, as in the full view's composer.
function PanelAccess(props: { pane: LivePane }) {
  const [open, setOpen] = createSignal(false)
  const access = () => props.pane.access_mode ?? 'full_access'
  const pick = (value: AccessLevel) => {
    setOpen(false)
    if (value !== access()) void store.updateThreadSettings(props.pane, { access_mode: value })
  }
  return (
    <div
      class="mt-2 flex"
      onKeyDown={(event) => {
        if (event.key !== 'Escape' || !open()) return
        event.stopPropagation()
        setOpen(false)
      }}
    >
      <Show when={open()}>
        <button type="button" class="fixed inset-0 z-20 cursor-default" aria-label="Close menu" onClick={() => setOpen(false)} />
      </Show>
      <AccessPicker access={access()} open={open()} onToggle={() => setOpen(!open())} onPick={pick} />
    </div>
  )
}

// ---- Shared form pieces -----------------------------------------------------

const FIELD_CLASS = 'w-full rounded-[7px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2.5 py-2 text-[13.5px] text-[var(--text)] outline-none focus:border-[var(--accent)]'
const LABEL_CLASS = 'block text-[12px] font-medium text-[var(--text-muted)]'
const SECONDARY_BUTTON = 'min-h-[40px] rounded-[7px] border border-[var(--border-muted)] px-3 text-[13px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40'
const PRIMARY_BUTTON = 'min-h-[40px] rounded-[7px] bg-[var(--accent)] px-4 text-[13px] font-medium text-black disabled:cursor-default disabled:opacity-40'

/// A single-choice grid with a roving tab stop: Tab enters on the selected
/// item, arrows (Up/Down by row), Home and End move and select.
function RadioGrid<T extends string>(props: {
  label: string
  items: readonly T[]
  value: T
  columns: number
  onChange: (value: T) => void
  itemLabel: (item: T) => string
  itemClass: (selected: boolean) => string
  children: (item: T, selected: () => boolean) => JSX.Element
  class?: string
}) {
  let root: HTMLDivElement | undefined
  const move = (event: KeyboardEvent) => {
    const index = Math.max(0, props.items.indexOf(props.value))
    const last = props.items.length - 1
    const next = (() => {
      switch (event.key) {
        case 'ArrowRight': return Math.min(last, index + 1)
        case 'ArrowLeft': return Math.max(0, index - 1)
        case 'ArrowDown': return Math.min(last, index + props.columns)
        case 'ArrowUp': return Math.max(0, index - props.columns)
        case 'Home': return 0
        case 'End': return last
        default: return null
      }
    })()
    if (next === null) return
    event.preventDefault()
    event.stopPropagation()
    props.onChange(props.items[next]!)
    const button = root?.querySelectorAll<HTMLElement>('[role="radio"]')[next]
    button?.focus()
    button?.scrollIntoView({ block: 'nearest' })
  }
  return (
    <div
      ref={(node) => { root = node }}
      role="radiogroup"
      aria-label={props.label}
      class={`grid gap-1.5 ${props.class ?? ''}`}
      style={{ 'grid-template-columns': `repeat(${props.columns}, minmax(0, 1fr))` }}
      onKeyDown={move}
    >
      <For each={props.items}>
        {(item) => {
          const selected = () => item === props.value
          return (
            <button
              type="button"
              role="radio"
              aria-checked={selected()}
              aria-label={props.itemLabel(item)}
              tabindex={selected() ? 0 : -1}
              class={props.itemClass(selected())}
              onClick={() => props.onChange(item)}
            >
              {props.children(item, selected)}
            </button>
          )
        }}
      </For>
    </div>
  )
}

const pickerTile = (selected: boolean) =>
  `flex flex-col items-center gap-0.5 rounded-[12px] border-2 px-1 pt-1.5 pb-1 text-[10.5px] text-[var(--text-subtle)] ${
    selected ? 'border-[var(--accent)] bg-[var(--accent-wash)] text-[var(--text)]' : 'border-transparent hover:bg-[var(--accent-hover)]'
  }`

function LookGrid(props: { value: CompanionLook; shape: CubbyShape; color: string; columns?: number; onChange: (look: CompanionLook) => void }) {
  return (
    <RadioGrid
      label="Look"
      items={COMPANION_LOOKS}
      value={props.value}
      columns={props.columns ?? 5}
      onChange={props.onChange}
      itemLabel={(look) => LOOK_LABELS[look]}
      itemClass={pickerTile}
    >
      {(look) => (
        <>
          <CompanionAvatar look={look} shape={look === 'cubby' ? props.shape : undefined} color={props.color} state="idle" class="h-11 w-11" still />
          <span aria-hidden="true">{LOOK_LABELS[look]}</span>
        </>
      )}
    </RadioGrid>
  )
}

/// Harness + model. Only real harnesses; the model list is the composer's
/// catalog for that harness, preselecting its default model. Changing the
/// harness re-defaults the model; until the user picks a model (or `keepModel`
/// holds a saved one), it follows the catalog's default as the live list loads.
/// Harness + model, then Effort and Fast when the harness and model offer
/// them. Only real harnesses; the model list is the composer's catalog for
/// that harness, preselecting its default model. Changing the harness
/// re-defaults the model, effort and speed; until the user picks a model (or
/// `keepModel` holds a saved one), it follows the catalog default as the live
/// list loads.
export function BrainFields(props: {
  provider: string
  model: string
  effort?: string
  speed?: string
  onProvider: (value: string) => void
  onModel: (value: string) => void
  onEffort?: (value: string) => void
  onSpeed?: (value: string) => void
  idPrefix: string
  keepModel?: boolean
}) {
  const [picked, setPicked] = createSignal(Boolean(props.keepModel))
  createEffect(() => store.ensureProviderModels(props.provider))
  const catalog = createMemo(() => modelCatalog(props.provider).map((row) => ({ value: row.value, label: row.label })))
  createEffect(() => {
    const options = catalog()
    if (options.length === 0) return
    if (!props.model || (!picked() && !options.some((row) => row.value === props.model))) {
      untrack(() => props.onModel(defaultModel(props.provider, options)))
    }
  })
  const models = createMemo(() => {
    const options = [...catalog()]
    if (props.model && !options.some((row) => row.value === props.model)) options.unshift({ value: props.model, label: props.model })
    return options
  })
  const extras = createMemo(() => brainExtras(props.provider, props.model, store.providerModels(props.provider)))
  // A model without the saved effort / speed drops back to the defaults.
  createEffect(() => {
    const next = normalizeBrainExtras(props.effort ?? '', props.speed ?? '', extras())
    untrack(() => {
      if (props.onEffort && next.effort !== (props.effort ?? '')) props.onEffort(next.effort)
      if (props.onSpeed && next.speed !== (props.speed ?? '')) props.onSpeed(next.speed)
    })
  })
  return (
    <div class="grid grid-cols-2 gap-2">
      <label class={LABEL_CLASS} for={`${props.idPrefix}-provider`}>
        Brain
        <select
          id={`${props.idPrefix}-provider`}
          class={`${FIELD_CLASS} mt-1 cursor-pointer`}
          value={props.provider}
          onChange={(event) => {
            const next = event.currentTarget.value
            setPicked(false)
            props.onProvider(next)
            props.onModel(defaultModel(next, store.providerModels(next)))
            props.onEffort?.('')
            props.onSpeed?.('')
          }}
        >
          <For each={[...COMPANION_HARNESSES]}>{(row) => <option value={row}>{providerLabel(row)}</option>}</For>
        </select>
      </label>
      <label class={LABEL_CLASS} for={`${props.idPrefix}-model`}>
        Model
        <select
          id={`${props.idPrefix}-model`}
          class={`${FIELD_CLASS} mt-1 cursor-pointer`}
          value={props.model}
          onChange={(event) => {
            setPicked(true)
            props.onModel(event.currentTarget.value)
          }}
        >
          <For each={models()}>{(row) => <option value={row.value} selected={row.value === props.model}>{row.label}</option>}</For>
        </select>
      </label>
      <Show when={props.onEffort && extras().efforts.length > 0}>
        <label class={LABEL_CLASS} for={`${props.idPrefix}-effort`}>
          Effort
          <select
            id={`${props.idPrefix}-effort`}
            class={`${FIELD_CLASS} mt-1 cursor-pointer`}
            value={props.effort ?? ''}
            onChange={(event) => props.onEffort?.(event.currentTarget.value)}
          >
            <For each={extras().efforts}>{(row) => <option value={row.value} selected={row.value === (props.effort ?? '')}>{row.label}</option>}</For>
          </select>
        </label>
      </Show>
      <Show when={props.onSpeed && extras().fast}>
        <div class={`${LABEL_CLASS} flex flex-col`}>
          <span id={`${props.idPrefix}-fast-label`}>Fast mode</span>
          <span class="mt-1 flex min-h-[38px] items-center gap-2">
            <button
              type="button"
              role="switch"
              class="settings-switch"
              aria-checked={props.speed === 'fast'}
              aria-labelledby={`${props.idPrefix}-fast-label`}
              onClick={() => props.onSpeed?.(props.speed === 'fast' ? '' : 'fast')}
            />
            <span class="text-[12px] font-normal text-[var(--text-subtle)]">{props.speed === 'fast' ? 'On' : 'Off'}</span>
          </span>
        </div>
      </Show>
    </div>
  )
}

function AutonomyPicker(props: { value: CompanionAutonomy; onChange: (value: CompanionAutonomy) => void }) {
  return (
    <div class="mt-4">
      <span class={LABEL_CLASS} id="companion-autonomy-label">How independent?</span>
      <RadioGrid
        label="How independent?"
        items={COMPANION_AUTONOMY}
        value={props.value}
        columns={3}
        class="mt-1"
        onChange={props.onChange}
        itemLabel={(row) => `${AUTONOMY_INFO[row].label}: ${AUTONOMY_INFO[row].detail}`}
        itemClass={(selected) => `rounded-[10px] border px-2 py-2 text-left text-[11.5px] leading-snug ${
          selected ? 'border-[var(--accent)] bg-[var(--accent-wash)] text-[var(--text)]' : 'border-[var(--border-muted)] text-[var(--text-muted)] hover:bg-[var(--accent-hover)]'
        }`}
      >
        {(row) => (
          <>
            <b class="block text-[12.5px] text-[var(--text)]">{AUTONOMY_INFO[row].label}</b>
            {AUTONOMY_INFO[row].detail}
          </>
        )}
      </RadioGrid>
    </div>
  )
}

/// "Auto · follows theme" style summary of a stored color.
function colorSummary(color: string): string {
  if (color === 'auto') return companionPrefs.matchThemeColors() ? 'Auto · follows theme' : 'Auto · Original (theme matching off)'
  if (color === 'original') return 'Original colors'
  return `Custom ${color}`
}

function appearanceSummary(look: CompanionLook, shape: CubbyShape, color: string): string {
  return [LOOK_LABELS[look], look === 'cubby' ? SHAPE_LABELS[shape] : null, colorSummary(color)].filter(Boolean).join(' · ')
}

// ---- Appearance sheet ---------------------------------------------------------

export interface Appearance {
  look: CompanionLook
  shape: CubbyShape
  color: string
}

const SWATCH_NAMES: Record<string, string> = {
  '#f4f4f4': 'White', '#8b5a2b': 'Brown', '#ff3b3b': 'Red', '#ff6a00': 'Orange', '#ff9f0a': 'Amber', '#ffd60a': 'Yellow',
  '#00c46a': 'Green', '#00b8a9': 'Teal', '#0a84ff': 'Blue', '#8e5cf7': 'Purple', '#ff3ea5': 'Pink', '#8e8e93': 'Gray',
}
const COLOR_CHOICES: readonly string[] = ['auto', 'original', ...COLOR_SWATCHES]
const colorChoiceLabel = (color: string) =>
  color === 'auto' ? 'Auto · follows theme (default)' : color === 'original' ? 'Original Verde colors' : `${SWATCH_NAMES[color] ?? 'Custom'} ${color}`

function ShapeGrid(props: { value: CubbyShape; color: string; onChange: (shape: CubbyShape) => void }) {
  return (
    <RadioGrid
      label="Shape"
      items={CUBBY_SHAPES}
      value={props.value}
      columns={5}
      onChange={props.onChange}
      itemLabel={(row) => SHAPE_LABELS[row]}
      itemClass={pickerTile}
    >
      {(row) => (
        <>
          <CompanionAvatar look="cubby" shape={row} color={props.color} state="idle" class="h-11 w-11" still />
          <span aria-hidden="true">{SHAPE_LABELS[row]}</span>
        </>
      )}
    </RadioGrid>
  )
}

/// Auto (default), Original, then the 12 swatches.
function ColorGrid(props: { value: string; onChange: (color: string) => void }) {
  return (
    <RadioGrid
      label="Color"
      items={COLOR_CHOICES}
      value={props.value}
      columns={7}
      class="justify-items-center gap-y-2.5"
      onChange={props.onChange}
      itemLabel={colorChoiceLabel}
      itemClass={(selected) => `cmp-swatch grid h-8 w-8 place-items-center rounded-full text-[10px] font-extrabold outline-offset-[3px] ${selected ? 'outline-2 outline-[var(--text-muted)]' : ''}`}
    >
      {(row) => (
        <span
          class="grid h-full w-full place-items-center rounded-full"
          style={{
            background: row === 'auto'
              ? 'conic-gradient(var(--accent) 0 25%, var(--warning) 0 50%, var(--danger) 0 75%, var(--blue, #5aa9ff) 0)'
              : row === 'original' ? 'conic-gradient(#50c878 0 50%, #fbbf24 0)' : row,
            color: row === 'auto' ? '#fff' : '#111',
            'text-shadow': row === 'auto' ? '0 1px 2px #000' : undefined,
          }}
          title={colorChoiceLabel(row)}
        >
          {row === 'auto' ? 'A' : row === 'original' ? 'O' : ''}
        </span>
      )}
    </RadioGrid>
  )
}

type AppearanceTab = 'look' | 'shape' | 'color'

/// Edit › Appearance: Look / Shape (Cubby only) / Color, with a live preview.
/// Changes stay local until Done; Escape or Back discards them.
function AppearanceSheet(props: { name: string; value: Appearance; onDone: (value: Appearance) => void; onCancel: () => void }) {
  let root: HTMLDivElement | undefined
  const [look, setLook] = createSignal<CompanionLook>(props.value.look)
  const [shape, setShape] = createSignal<CubbyShape>(props.value.shape)
  const [color, setColor] = createSignal(props.value.color)
  const [tab, setTab] = createSignal<AppearanceTab>(props.value.look === 'cubby' ? 'shape' : 'look')
  const tabs = createMemo<AppearanceTab[]>(() => (look() === 'cubby' ? ['look', 'shape', 'color'] : ['look', 'color']))
  // Leaving Cubby hides the Shape tab.
  createEffect(() => { if (look() !== 'cubby' && tab() === 'shape') setTab('look') })
  const preview = () => effectiveColor(color(), companionPrefs.matchThemeColors())
  onMount(() => queueMicrotask(() => root?.querySelector<HTMLElement>('[role="tab"][aria-selected="true"]')?.focus()))

  const tabKeys = (event: KeyboardEvent) => {
    const list = tabs()
    const index = list.indexOf(tab())
    const next = event.key === 'ArrowRight' ? (index + 1) % list.length
      : event.key === 'ArrowLeft' ? (index - 1 + list.length) % list.length
        : event.key === 'Home' ? 0 : event.key === 'End' ? list.length - 1 : -1
    if (next < 0) return
    event.preventDefault()
    setTab(list[next]!)
    root?.querySelector<HTMLElement>(`#companion-appearance-tab-${list[next]}`)?.focus()
  }

  return (
    <div
      ref={(node) => { root = node }}
      class="min-h-0 flex-1 overflow-y-auto px-4 py-3 scrollbar-thin"
      role="group"
      aria-label={`Appearance for ${props.name}`}
      onKeyDown={(event) => {
        if (event.key !== 'Escape' || event.isComposing) return
        event.preventDefault()
        event.stopPropagation()
        props.onCancel()
      }}
    >
      <div class="flex items-center justify-between gap-2">
        <button type="button" class="grid h-9 w-9 place-items-center rounded-[7px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)]" aria-label="Back without changing" onClick={() => props.onCancel()}>
          <Icon name="chevron" class="h-5 w-5 rotate-180" />
        </button>
        <h3 class="text-[15px] font-semibold">Appearance</h3>
        <button
          type="button"
          class="rounded-full bg-[var(--text)] px-3.5 py-1.5 text-[13px] font-bold text-[var(--chat-black)]"
          onClick={() => props.onDone({ look: look(), shape: look() === 'cubby' ? shape() : DEFAULT_SHAPE, color: color() })}
        >
          Done
        </button>
      </div>

      <div class="mt-2 flex justify-center gap-1.5" role="tablist" aria-label="Appearance" onKeyDown={tabKeys}>
        <For each={tabs()}>
          {(row) => (
            <button
              type="button"
              role="tab"
              id={`companion-appearance-tab-${row}`}
              aria-selected={tab() === row}
              aria-controls="companion-appearance-panel"
              tabindex={tab() === row ? 0 : -1}
              class={`rounded-full px-3.5 py-1 text-[13px] ${tab() === row ? 'bg-[var(--panel-muted)] font-semibold text-[var(--text)]' : 'text-[var(--text-muted)] hover:text-[var(--text)]'}`}
              onClick={() => setTab(row)}
            >
              {row[0]!.toUpperCase() + row.slice(1)}
            </button>
          )}
        </For>
      </div>

      <div class="flex justify-center pt-3 pb-2">
        <CompanionAvatar look={look()} shape={shape()} color={color()} state="idle" class="h-[120px] w-[120px]" label={`${props.name} preview`} />
      </div>
      <p class="mb-3 select-text text-center text-[12px] text-[var(--text-subtle)]">{appearanceSummary(look(), shape(), color())}</p>

      <div id="companion-appearance-panel" role="tabpanel" aria-labelledby={`companion-appearance-tab-${tab()}`} class="rounded-[16px] bg-[var(--chat-black)] p-3">
        <Show when={tab() === 'look'}>
          <LookGrid value={look()} shape={shape()} color={preview()} onChange={(next) => setLook(next)} />
        </Show>
        <Show when={tab() === 'shape'}>
          <ShapeGrid value={shape()} color={preview()} onChange={setShape} />
        </Show>
        <Show when={tab() === 'color'}>
          <p class="mb-2 select-text text-[11.5px] text-[var(--text-subtle)]">
            Auto follows your theme{companionPrefs.matchThemeColors() ? '' : ' (theme matching is off in Settings, so Auto uses Original)'}. Original keeps Verde's colors.
          </p>
          <ColorGrid value={color()} onChange={setColor} />
          <button
            type="button"
            class="mt-3 text-[13px] text-[var(--accent)] hover:underline disabled:cursor-default disabled:opacity-50 disabled:no-underline"
            disabled={color() === 'auto'}
            onClick={() => setColor('auto')}
          >
            Reset to default (Auto)
          </button>
        </Show>
      </div>
      <Show when={look() !== 'cubby'}>
        <p class="mt-2 text-[11.5px] text-[var(--text-subtle)]">Shapes are only offered for the Cubby look.</p>
      </Show>
    </div>
  )
}

/// The avatar preview plus a button that opens the Appearance sheet.
function AppearanceButton(props: { appearance: Appearance; name: string; onOpen: () => void; ref?: (node: HTMLButtonElement) => void }) {
  return (
    <button
      type="button"
      ref={(node) => props.ref?.(node)}
      class="mt-1 flex w-full items-center gap-3 rounded-[10px] border border-[var(--border-muted)] px-3 py-2 text-left hover:bg-[var(--accent-hover)]"
      aria-label={`Appearance: ${appearanceSummary(props.appearance.look, props.appearance.shape, props.appearance.color)}. Change`}
      onClick={() => props.onOpen()}
    >
      <CompanionAvatar look={props.appearance.look} shape={props.appearance.shape} color={props.appearance.color} state="idle" class="h-12 w-12" />
      <span class="min-w-0 flex-1">
        <span class="block text-[13px] text-[var(--text)]">Appearance</span>
        <span class="block truncate text-[11.5px] text-[var(--text-subtle)]">
          {appearanceSummary(props.appearance.look, props.appearance.shape, props.appearance.color)}
        </span>
      </span>
      <Icon name="chevron" class="h-4 w-4 text-[var(--text-subtle)]" />
    </button>
  )
}

// ---- Create -------------------------------------------------------------------

function CompanionCreate(props: { onDone: () => void; onCancel: () => void }) {
  let nameField: HTMLInputElement | undefined
  const taken = () => companion.companions().map((row) => row.name)
  let seed = Math.floor(Math.random() * 1000)
  const [name, setName] = createSignal(suggestName(taken(), seed))
  const [appearance, setAppearance] = createSignal<Appearance>({ look: DEFAULT_LOOK, shape: DEFAULT_SHAPE, color: 'auto' })
  const [provider, setProvider] = createSignal(preferredHarness())
  const [model, setModel] = createSignal(defaultModel(provider(), store.providerModels(provider())))
  const [effort, setEffort] = createSignal('')
  const [speed, setSpeed] = createSignal('')
  const [autonomy, setAutonomy] = createSignal<CompanionAutonomy>('steady')
  const cleaned = () => cleanCompanionName(name())
  const duplicate = () => taken().some((row) => row.toLowerCase() === cleaned().toLowerCase())
  const full = () => companion.companions().length >= MAX_COMPANIONS

  onMount(() => queueMicrotask(() => nameField?.focus()))
  const preview = () => effectiveColor(appearance().color, companionPrefs.matchThemeColors())

  const submit = async () => {
    if (!cleaned() || duplicate() || full()) return
    const result = await companion.mutate(
      () => createCompanion(call, {
        name: cleaned(), ...appearance(), autonomy: autonomy(), provider: provider(), model: model(), effort: effort(), speed: speed(),
      }),
      (current, created) => applyCompanion(current, created.revision, created.companion),
    )
    if (!result) return
    await companion.select(result.companion.id)
    props.onDone()
  }

  return (
      <form
        class="min-h-0 flex-1 overflow-y-auto px-4 py-4 scrollbar-thin"
        onSubmit={(event) => {
          event.preventDefault()
          void submit()
        }}
      >
        <p class="select-text text-[12px] text-[var(--text-subtle)]">Lives in Companions · works across all your workspaces.</p>

        <div class="mt-2 flex flex-col items-center">
          <CompanionAvatar
            look={appearance().look}
            shape={appearance().shape}
            color={appearance().color}
            state="idle"
            class="h-24 w-24"
            label={`${cleaned() || 'New companion'} preview`}
          />
          <p class="mt-1 select-text text-[12px] text-[var(--text-subtle)]">
            {appearanceSummary(appearance().look, appearance().shape, appearance().color)}
          </p>
        </div>

        <span class={`${LABEL_CLASS} mt-3`}>Pick a look</span>
        <div class="mt-1">
          <LookGrid
            value={appearance().look}
            shape={appearance().shape}
            color={preview()}
            onChange={(look) => setAppearance((prev) => ({ ...prev, look }))}
          />
        </div>

        <Show when={appearance().look === 'cubby'}>
          <span class={`${LABEL_CLASS} mt-4`}>Shape</span>
          <div class="mt-1 rounded-[12px] bg-[var(--chat-black)] p-2">
            <ShapeGrid value={appearance().shape} color={preview()} onChange={(shape) => setAppearance((prev) => ({ ...prev, shape }))} />
          </div>
        </Show>

        <span class={`${LABEL_CLASS} mt-4`}>Color</span>
        <div class="mt-1 rounded-[12px] bg-[var(--chat-black)] p-3">
          <ColorGrid value={appearance().color} onChange={(color) => setAppearance((prev) => ({ ...prev, color }))} />
          <p class="mt-2 select-text text-[12px] text-[var(--text-subtle)]">{colorSummary(appearance().color)}</p>
        </div>

        <label class={`${LABEL_CLASS} mt-4`} for="companion-create-name">Name it</label>
        <div class="mt-1 flex gap-2">
          <input
            id="companion-create-name"
            ref={(node) => { nameField = node }}
            class={FIELD_CLASS}
            value={name()}
            maxLength={NAME_MAX_BYTES}
            autocomplete="off"
            aria-invalid={duplicate() || !cleaned()}
            aria-describedby="companion-create-name-help"
            onInput={(event) => setName(event.currentTarget.value)}
          />
          <button
            type="button"
            class={`${SECONDARY_BUTTON} shrink-0`}
            aria-label="Suggest a name"
            title="Suggest a name"
            onClick={() => { seed += 1; setName(suggestName(taken(), seed)) }}
          >
            <span aria-hidden="true">🎲</span>
          </button>
        </div>
        <p id="companion-create-name-help" class={`mt-1 text-[12px] ${duplicate() ? 'text-[var(--warning)]' : 'text-[var(--text-subtle)]'}`}>
          {duplicate() ? 'Another companion already has that name.' : `The name everyone sees. "${LOOK_LABELS[appearance().look]}" is just the look.`}
        </p>

        <div class="mt-4">
          <BrainFields idPrefix="companion-create" provider={provider()} model={model()} effort={effort()} speed={speed()} onProvider={setProvider} onModel={setModel} onEffort={setEffort} onSpeed={setSpeed} />
        </div>
        <AutonomyPicker value={autonomy()} onChange={setAutonomy} />

        <div class="mt-5 flex flex-wrap items-center justify-end gap-2">
          <button type="button" class={SECONDARY_BUTTON} onClick={() => props.onCancel()}>Cancel</button>
          <button
            type="submit"
            class={PRIMARY_BUTTON}
            disabled={companion.saving() || !cleaned() || duplicate() || full()}
            title={full() ? `Up to ${MAX_COMPANIONS} companions` : undefined}
          >
            Meet {cleaned() || 'your companion'} →
          </button>
        </div>
      </form>
  )
}

// ---- Edit -------------------------------------------------------------------

export function CompanionEdit(props: { companion: Companion; onDone?: () => void }) {
  let appearanceButton: HTMLButtonElement | undefined
  const [name, setName] = createSignal(props.companion.name)
  const [appearance, setAppearance] = createSignal<Appearance>({
    look: props.companion.look, shape: props.companion.shape, color: props.companion.color,
  })
  const [orders, setOrders] = createSignal(props.companion.orders)
  const [provider, setProvider] = createSignal(props.companion.provider || preferredHarness())
  const [model, setModel] = createSignal(props.companion.provider ? props.companion.model : '')
  const [effort, setEffort] = createSignal(props.companion.effort)
  const [speed, setSpeed] = createSignal(props.companion.speed)
  const [autonomy, setAutonomy] = createSignal<CompanionAutonomy>(props.companion.autonomy)
  const [scope, setScope] = createSignal<CompanionScope>(props.companion.scope)
  const [scopeIds, setScopeIds] = createSignal<string[]>(props.companion.scope_workspace_ids)
  const [sheet, setSheet] = createSignal(false)
  const [confirmRemove, setConfirmRemove] = createSignal(false)
  const done = () => (props.onDone ? props.onDone() : companion.setView('chat'))

  const cleanedName = () => cleanCompanionName(name())
  const ownWorkspace = () => companion.threadWorkspace(props.companion)
  const reachable = createMemo(() => store.workspaces().filter((row) => !row.archived && row.workspace_id !== ownWorkspace()))
  const patch = createMemo(() => diffPatch(props.companion, {
    name: name(), ...appearance(), orders: orders(), provider: provider(), model: model(), effort: effort(), speed: speed(), autonomy: autonomy(),
    scope: scope(), scope_workspace_ids: scopeIds(),
  }))
  const scopeInvalid = () => scope() === 'selected' && scopeIds().length === 0
  const toggleWorkspace = (id: string, on: boolean) =>
    setScopeIds((prev) => (on ? [...new Set([...prev, id])] : prev.filter((row) => row !== id)))
  const closeSheet = () => {
    setSheet(false)
    queueMicrotask(() => appearanceButton?.focus())
  }

  const saveChanges = async () => {
    // A brain is always explicit: never save or switch to an empty model.
    if (!model()) setModel(defaultModel(provider(), store.providerModels(provider())))
    const changes = patch()
    if (!cleanedName()) {
      store.setNotice('Give your companion a name.')
      return
    }
    if (!changes || scopeInvalid()) return
    const brainChanged = changes.provider !== undefined || changes.model !== undefined || changes.effort !== undefined || changes.speed !== undefined
    const saved = await companion.update(props.companion.id, changes)
    // The live thread owns the brain of an existing conversation; carry the
    // change over when it is idle so the next turn uses it.
    const live = store.companionPane()
    if (saved && brainChanged && provider() && live && companion.active()?.id === props.companion.id && !store.paneWorking(live)) {
      await store.updateThreadSettings(live, threadBrain(provider(), model(), effort(), speed()))
    }
    if (saved) done()
  }

  return (
    <Show
      when={!sheet()}
      fallback={<AppearanceSheet name={cleanedName() || props.companion.name} value={appearance()} onCancel={closeSheet} onDone={(value) => { setAppearance(value); closeSheet() }} />}
    >
      <form
        class="min-h-0 flex-1 overflow-y-auto px-4 py-4 scrollbar-thin"
        onSubmit={(event) => {
          event.preventDefault()
          void saveChanges()
        }}
      >
        <label class={LABEL_CLASS} for="companion-name">Name</label>
        <input
          id="companion-name"
          class={`${FIELD_CLASS} mt-1`}
          value={name()}
          maxLength={NAME_MAX_BYTES}
          autocomplete="off"
          onInput={(event) => setName(event.currentTarget.value)}
        />

        <span class={`${LABEL_CLASS} mt-4`}>Appearance</span>
        <AppearanceButton appearance={appearance()} name={cleanedName()} ref={(node) => { appearanceButton = node }} onOpen={() => setSheet(true)} />

        <fieldset class="mt-4">
          <legend class={LABEL_CLASS}>Works across</legend>
          <RadioGrid
            label="Works across"
            items={['all', 'selected'] as const}
            value={scope()}
            columns={2}
            class="mt-1"
            onChange={(value) => setScope(value)}
            itemLabel={(row) => (row === 'all' ? 'All workspaces, new ones too' : 'Only selected workspaces')}
            itemClass={(selected) => `flex items-center gap-2 rounded-[8px] border px-2.5 py-2 text-left text-[13px] ${
              selected ? 'border-[var(--accent)] bg-[var(--accent-wash)] text-[var(--text)]' : 'border-[var(--border-muted)] text-[var(--text-muted)] hover:bg-[var(--accent-hover)]'
            }`}
          >
            {(row, selected) => (
              <>
                <span class={`grid h-3.5 w-3.5 shrink-0 place-items-center rounded-full border ${selected() ? 'border-[var(--accent)]' : 'border-[var(--text-subtle)]'}`} aria-hidden="true">
                  <Show when={selected()}><span class="h-1.5 w-1.5 rounded-full bg-[var(--accent)]" /></Show>
                </span>
                <span>
                  {row === 'all' ? 'All workspaces' : 'Only selected…'}
                  <Show when={row === 'all'}><span class="block text-[11px] text-[var(--text-subtle)]">new ones too</span></Show>
                </span>
              </>
            )}
          </RadioGrid>
          <Show when={scope() === 'selected'}>
            <ul class="mt-2 flex max-h-48 flex-col gap-0.5 overflow-y-auto rounded-[8px] border border-[var(--border-muted)] p-1.5 scrollbar-thin" aria-label="Workspaces this companion can reach">
              <For each={reachable()} fallback={<li class="px-2 py-1.5 text-[12.5px] text-[var(--text-muted)]">No workspaces yet.</li>}>
                {(row) => (
                  <li>
                    <label class="flex min-h-[34px] cursor-pointer items-center gap-2 rounded-[6px] px-2 text-[13px] hover:bg-[var(--accent-hover)]">
                      <input
                        type="checkbox"
                        class="h-4 w-4 cursor-pointer accent-[var(--accent)]"
                        checked={scopeIds().includes(row.workspace_id)}
                        onChange={(event) => toggleWorkspace(row.workspace_id, event.currentTarget.checked)}
                      />
                      <span class="min-w-0 flex-1 truncate">{row.label}</span>
                    </label>
                  </li>
                )}
              </For>
            </ul>
            <p class={`mt-1 text-[12px] ${scopeInvalid() ? 'text-[var(--warning)]' : 'text-[var(--text-subtle)]'}`} role={scopeInvalid() ? 'alert' : undefined}>
              {scopeInvalid() ? 'Pick at least one workspace, or choose All workspaces.' : scopeSummary({ scope: scope(), scope_workspace_ids: scopeIds() }, workspaceLabel)}
            </p>
          </Show>
        </fieldset>

        <div class="mt-4">
          <BrainFields idPrefix="companion-edit" provider={provider()} model={model()} effort={effort()} speed={speed()} onProvider={setProvider} onModel={setModel} onEffort={setEffort} onSpeed={setSpeed} keepModel={Boolean(props.companion.provider && props.companion.model)} />
        </div>
        <AutonomyPicker value={autonomy()} onChange={setAutonomy} />

        <label class={`${LABEL_CLASS} mt-4`} for="companion-orders">Standing orders</label>
        <textarea
          id="companion-orders"
          class={`${FIELD_CLASS} mt-1 min-h-[96px] resize-y`}
          rows={4}
          placeholder="Always run the tests before calling work done."
          value={orders()}
          onInput={(event) => setOrders(event.currentTarget.value)}
        />
        <p class="mt-1 text-[12px] text-[var(--text-subtle)]">Included with every message to {cleanedName() || 'your companion'}.</p>

        <div class="mt-5 flex flex-wrap items-center gap-2">
          <button
            type="submit"
            class={PRIMARY_BUTTON}
            disabled={companion.saving() || !patch() || !cleanedName() || scopeInvalid()}
          >
            Save
          </button>
          <button type="button" class={SECONDARY_BUTTON} onClick={() => done()}>
            Cancel
          </button>
          <Show when={props.companion.thread_id}>
            <button
              type="button"
              class={SECONDARY_BUTTON}
              disabled={companion.saving()}
              title="Archive this conversation and start a fresh one"
              onClick={() => void companion.startNewConversation(props.companion.id).then((ok) => { if (ok) done() })}
            >
              New conversation
            </button>
          </Show>
        </div>

        <div class="mt-6 border-t border-[var(--border-muted)] pt-4">
          <Show
            when={confirmRemove()}
            fallback={
              <button
                type="button"
                class={`${SECONDARY_BUTTON} text-[var(--danger)] hover:bg-[color-mix(in_srgb,var(--danger)_12%,transparent)]`}
                disabled={companion.saving()}
                onClick={() => setConfirmRemove(true)}
              >
                Remove {props.companion.name}
              </button>
            }
          >
            <div class="flex flex-wrap items-center gap-2" role="alert">
              <span class="select-text text-[13px]">Remove {props.companion.name}? Its conversation and memory are deleted.</span>
              <button
                type="button"
                class="min-h-[40px] rounded-[7px] bg-[var(--danger)] px-3 text-[13px] font-medium text-black disabled:cursor-default disabled:opacity-40"
                disabled={companion.saving()}
                onClick={() => void companion.remove(props.companion.id).then((ok) => {
                  if (!ok) return
                  if (companion.companions().length === 0) companion.setView('create')
                  else done()
                })}
              >
                Remove
              </button>
              <button type="button" class={SECONDARY_BUTTON} onClick={() => setConfirmRemove(false)}>
                Keep
              </button>
            </div>
          </Show>
        </div>
      </form>
    </Show>
  )
}
