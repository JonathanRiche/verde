import { ChatSearchButton, MAIN_CHAT_FIND, mountedChatFind } from './ChatFindBar'
import {
  For, Match, Show, Switch, createEffect, createMemo, createResource, createSignal, on, onCleanup, onMount, untrack, type JSX,
} from 'solid-js'

import { COMPANIONS_WORKSPACE_ID, companionBrainFromPane, diffPatch, type Companion } from '../lib/companion'
import {
  ATTENTION_DOT, ATTENTION_LABEL, MEMORY_MAX_BYTES, activityLabel, answerApproval, crewByWorkspace, fetchActivity,
  crewStartedAt, fetchMemory, fetchRoutines, nextUp, relativeTime, rememberedFromMessage, resolveSelfChange, selfToolChip, rememberedEntries, stripMemoryMarkers, undoMemory, updateDecision, resolveAccess, resolveRoutine, runRoutine, setRoutineEnabled,
  isMemoryConflict, writeMemory, type ActivityEvent, type CrewEntry, type MemoryFile, type R2Read, type Routine,
} from '../lib/companion_r2'
import { sameApproval } from '../lib/approvals'
import { call, companion } from '../lib/companion_state'
import type { ChatHost } from '../lib/connections'
import { questions } from '../lib/question_state'
import { needs } from '../lib/needs_state'
import type { NeedsInbox, NeedsItem } from '../lib/needs_you'
import { companionQuestions } from '../lib/questions'
import { store } from '../lib/store'
import type { LivePane, Message } from '../lib/types'
import { providerLabel } from '../lib/web_actions'
import { effortLabel, modelOptionsFor } from '../lib/models'
import { companionPrefs } from '../lib/companion_prefs'
import { ChatPane, type TranscriptExtra } from './ChatPane'
import { BrainFields, CompanionEdit, companionRowState, threadBrain } from './Companion'
import { CompanionAvatar } from './CompanionAvatar'
import { Icon } from './Icons'
import { RuleChipView, RulesTab, revealRule, useCompanionRules } from './CompanionRules'
import { DelegationsTab } from './CompanionDelegations'
import { FilesTab } from './CompanionFiles'
import { SkillsTab } from './CompanionSkills'
import { ChangeChip } from './CompanionChangeDetail'
import { extraChangeChip } from '../lib/companion_change'
import { QuestionCardView } from './QuestionCard'

/// The full companion view (Revision R2.2, mockup section 4): header with
/// scope and brain in ⋯; the companion's conversation in the normal
/// chat view with crew cards; and the right panel tabs. Also the global
/// Needs-you list opened from the sidebar.

const workspaceLabel = (id: string) => store.workspaces().find((row) => row.workspace_id === id)?.label ?? id
/// Where a chat lives: its machine when that is another one, else its workspace.
const placeLabel = (row: { workspace_id: string; host?: ChatHost | null }) => store.remoteHostName(row.host) ?? workspaceLabel(row.workspace_id)
const errorText = (error: unknown, fallback: string) => (error instanceof Error ? error.message : fallback)
const reachableWorkspaces = () =>
  store.workspaces().filter((row) => !row.archived && row.workspace_id !== COMPANIONS_WORKSPACE_ID)
const BUTTON = 'min-h-[32px] rounded-[7px] border border-[var(--border-muted)] px-2.5 text-[12.5px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40'
const PRIMARY = 'min-h-[32px] rounded-[7px] bg-[var(--accent)] px-2.5 text-[12.5px] font-medium text-black disabled:cursor-default disabled:opacity-40'
const DANGER = 'min-h-[32px] rounded-[7px] border border-[color-mix(in_srgb,var(--danger)_55%,var(--border-muted))] px-2.5 text-[12.5px] text-[var(--danger)] hover:bg-[color-mix(in_srgb,var(--danger)_12%,transparent)] disabled:cursor-default disabled:opacity-40'

/// Runs an action with a busy flag and a notice on failure.
function useAction() {
  const [busy, setBusy] = createSignal(false)
  const run = async (action: () => Promise<unknown>, fallback: string) => {
    if (busy()) return false
    setBusy(true)
    try {
      await action()
      return true
    } catch (error) {
      store.setNotice(errorText(error, fallback))
      return false
    } finally {
      setBusy(false)
    }
  }
  return { busy, run }
}

/// Whether the viewport is wide enough for the side-by-side rail.
function useWide() {
  const query = typeof window !== 'undefined' ? window.matchMedia('(min-width: 1180px)') : null
  const [wide, setWide] = createSignal(query?.matches ?? true)
  if (query) {
    const listener = () => setWide(query.matches)
    query.addEventListener('change', listener)
    onCleanup(() => query.removeEventListener('change', listener))
  }
  return wide
}

/// A popover anchored under a trigger: Escape and outside clicks close it,
/// focus moves in on open and back to the trigger on close.
function Popover(props: {
  open: boolean
  onClose: () => void
  trigger: () => HTMLElement | undefined
  label: string
  class?: string
  role?: 'dialog' | 'menu'
  children: JSX.Element
}) {
  let panel: HTMLDivElement | undefined
  createEffect(() => {
    if (!props.open) return
    queueMicrotask(() => panel?.querySelector<HTMLElement>('button:not(:disabled), input, select, textarea, [tabindex="0"]')?.focus())
    const onPointer = (event: PointerEvent) => {
      const target = event.target as Node
      if (panel?.contains(target) || props.trigger()?.contains(target)) return
      props.onClose()
    }
    window.addEventListener('pointerdown', onPointer, true)
    onCleanup(() => window.removeEventListener('pointerdown', onPointer, true))
  })
  const close = () => {
    props.onClose()
    queueMicrotask(() => props.trigger()?.focus())
  }
  return (
    <Show when={props.open}>
      <div
        ref={(node) => { panel = node }}
        role={props.role ?? 'dialog'}
        aria-label={props.label}
        class={`companion-ui anim-pop absolute z-30 mt-1 rounded-[10px] border border-[var(--border-muted)] bg-[var(--panel)] p-1.5 text-[13px] shadow-[0_12px_40px_rgba(0,0,0,0.45)] ${props.class ?? ''}`}
        onKeyDown={(event) => {
          if (event.key === 'Escape') {
            event.preventDefault()
            event.stopPropagation()
            close()
            return
          }
          if (props.role === 'menu' && (event.key === 'ArrowDown' || event.key === 'ArrowUp')) {
            const items = [...(panel?.querySelectorAll<HTMLElement>('[role="menuitem"]:not(:disabled)') ?? [])]
            const index = items.indexOf(document.activeElement as HTMLElement)
            const next = items[(index + (event.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length]
            event.preventDefault()
            next?.focus()
          }
        }}
      >
        {props.children}
      </div>
    </Show>
  )
}

// ---- Main area entry ------------------------------------------------------------

/// Rendered by App in place of the workspace canvas while open.
export function CompanionMainArea() {
  return (
    <div class="companion-ui flex min-h-0 flex-1 flex-col bg-[var(--chat-black)]">
      <Show when={companion.mainView() === 'needs'} fallback={
        <Show when={companion.active()?.id} keyed fallback={<NoCompanion />}>
          {/* Keyed by id: a changed row (status, model…) must not remount the
              view and drop an open tab or an unsaved Skills or Memory draft. */}
          {(_id) => <CompanionView companion={untrack(companion.active)!} />}
        </Show>
      }>
        <NeedsYouView />
      </Show>
    </div>
  )
}

function NoCompanion() {
  return (
    <div class="flex flex-1 flex-col items-center justify-center gap-3 p-8 text-center">
      <CompanionAvatar look="cubby" state="idle" class="h-24 w-24" />
      <p class="text-[15px]">You have no companions yet.</p>
      <div class="flex gap-2">
        <button type="button" class={PRIMARY} onClick={() => void companion.open('create')}>Create a companion</button>
        <button type="button" class={BUTTON} onClick={() => companion.closeMain()}>Close</button>
      </div>
    </div>
  )
}

// ---- Companion view ---------------------------------------------------------------

type RailTab = 'chat' | 'needs' | 'activity' | 'files' | 'crew' | 'routines' | 'memory' | 'skills' | 'rules' | 'decisions' | 'settings'

function CompanionView(props: { companion: Companion }) {
  // `props.companion` is the row at mount; read the live row by id.
  const row = () => companion.companions().find((item) => item.id === props.companion.id) ?? props.companion
  const wide = useWide()
  const [tab, setTab] = createSignal<RailTab>('needs')
  // Narrow windows show one tab at a time, starting on Chat, unless a text is
  // being edited: leaving its tab would drop the draft.
  const editingInRail = () => document.querySelector('#companion-rail-panel textarea') !== null
  createEffect(on(wide, (isWide) => {
    if (!isWide && tab() !== 'chat' && !editingInRail()) setTab('chat')
    if (isWide && tab() === 'chat') setTab('needs')
  }))
  const crew = createMemo(() => companion.crewIndex().filter((entry) => entry.companion_id === row().id))
  const [routines, { refetch: refetchRoutines }] = createResource(
    () => (store.connected() ? { id: row().id, thread_id: row().thread_id, rev: store.companionsRevision() } : null),
    (key) => fetchRoutines(call, key),
  )
  const routineList = () => (routines()?.status === 'ok' ? (routines() as { value: Routine[] }).value : [])
  const inbox = createMemo(() => companionInbox(row(), crew()))
  // "Open chat" on this companion's card shows its conversation.
  createEffect(on(questions.detailsRequest, (request) => {
    if (request?.companion_id === row().id && !wide()) setTab('chat')
  }, { defer: true }))
  // A "Using skill" chip: the Skills tab opens the named skill, unless another
  // tab holds an unsaved edit that leaving would drop.
  createEffect(() => {
    if (companion.skillRequest()?.companion_id !== row().id) return
    untrack(() => {
      if (tab() !== 'skills' && editingInRail()) {
        companion.clearSkillRequest()
        store.setNotice('Save or cancel your edit before opening the skill.')
      } else setTab('skills')
    })
  })
  // Crew cards sit in the transcript at the time each crew chat started.
  const [activity] = createResource(
    () => (store.connected() ? { id: row().id, crew: crew().length, rev: store.companionsRevision() } : null),
    (key) => fetchActivity(call, key.id, 200),
  )
  const crewExtras = (): TranscriptExtra[] => {
    const events = activity()?.status === 'ok' ? (activity() as { status: 'ok'; value: ActivityEvent[] }).value : []
    return crew().map((entry) => ({
      key: `crew:${entry.workspace_id}:${entry.thread_id}`,
      ts_ms: crewStartedAt(entry, events),
      version: `${entry.title}|${entry.attention}|${row().look}|${row().shape}|${row().color}`,
      render: () => <CrewCard entry={entry} owner={row()} />,
    }))
  }
  const pane = () => store.companionPane()
  // Standing rules and commitments (Revision R9): hidden when unsupported.
  const rules = useCompanionRules(row)
  createEffect(() => { if (tab() === 'rules' && !rules.available()) setTab(wide() ? 'needs' : 'chat') })
  const openRules = (rule_id?: string) => {
    if (!rules.available()) return
    setTab('rules')
    revealRule(rule_id)
  }
  // The composer's model / effort / fast pickers change the companion's brain
  // (Revision R3): mirror user changes on its thread back to the companion.
  createEffect(on(
    () => {
      const live = pane()
      return live ? `${live.thread_id}|${live.provider ?? ''}|${live.model ?? ''}|${live.reasoning_effort ?? ''}|${live.fast_mode === true}` : ''
    },
    (now, before) => {
      const live = pane()
      if (!now || !before || now === before || !live || before.split('|')[0] !== live.thread_id) return
      const patch = diffPatch(row(), companionBrainFromPane(live))
      if (patch && (patch.provider || patch.model || patch.effort !== undefined || patch.speed !== undefined)) void companion.update(row().id, patch)
    },
  ))
  const tabs = (): Array<{ id: RailTab; label: string; count?: number }> => [
    ...(wide() ? [] : [{ id: 'chat' as const, label: 'Chat' }]),
    { id: 'needs', label: 'Needs you', count: inbox().approvals.length + inbox().decisions.length + inbox().questions.length },
    { id: 'activity', label: 'Activity' },
    { id: 'files', label: 'Files' },
    { id: 'crew', label: 'Crew' },
    { id: 'routines', label: 'Routines' },
    { id: 'memory', label: 'Memory' },
    { id: 'skills', label: 'Skills' },
    ...(rules.available() ? [{ id: 'rules' as const, label: 'Rules' }] : []),
    { id: 'decisions', label: 'Decisions' },
    { id: 'settings', label: '⚙︎' },
  ]

  return (
    <div class="flex min-h-0 flex-1 flex-col">
      <CompanionHeader companion={row()} onEdit={() => setTab('settings')} onFind={pane() ? button => {
        if (!wide() && tab() !== 'chat') {
          setTab('chat')
          queueMicrotask(() => mountedChatFind(MAIN_CHAT_FIND)?.show(button))
        } else mountedChatFind(MAIN_CHAT_FIND)?.show(button)
      } : undefined} />
      {/* Narrow screens show one tab at a time, so the strip sits above the
          chat too; inside the rail it would be out of reach from Chat. */}
      <Show when={!wide()}><RailTabs tabs={tabs()} value={tab()} onChange={setTab} /></Show>
      <div class="flex min-h-0 flex-1">
        <Show when={wide() || tab() === 'chat'}>
          <div class="flex min-h-0 min-w-0 flex-1 flex-col">
            <Show when={pane()} fallback={<ConversationMissing companion={row()} />}>
              {(live) => <ChatPane pane={live()} embedded={{
                placeholder: `Message ${row().name}… (@ a workspace, chat or companion)`,
                extras: crewExtras,
                liveAvatar: (state) => <CompanionAvatar look={row().look} shape={row().shape} color={row().color} state={state} class="h-6 w-6" decorations={false} />,
                annotate: (message) => (
                  <>
                    <RememberedChip message={message} companion={row()} pane={live()} />
                    <SelfToolChipView message={message} companion={row()} pane={live()} onOpenMemory={() => setTab('memory')} />
                    <ExtraChangeChipView message={message} companion={row()} pane={live()} onOpenMemory={() => setTab('memory')} onOpenSkills={() => setTab('skills')} />
                    <RuleChipView message={message} data={rules} onOpen={openRules} companion_id={row().id} workspace_id={live().workspace_id} thread_id={live().thread_id} />
                  </>
                ),
              }} />}
            </Show>
          </div>
        </Show>
        <Show when={wide() || tab() !== 'chat'}>
          <aside class={`flex min-h-0 flex-col border-l border-[var(--border-muted)] bg-[var(--panel)] ${wide() ? 'w-[360px] shrink-0' : 'min-w-0 flex-1'}`}>
            <Show when={wide()}><RailTabs tabs={tabs()} value={tab()} onChange={setTab} /></Show>
            <div id="companion-rail-panel" role="tabpanel" class="min-h-0 flex-1 overflow-y-auto p-3 scrollbar-thin">
              <Switch>
                <Match when={tab() === 'needs'}>
                  <NeedsList inbox={inbox()} />
                  <Show when={wide()}>
                    <CrewByWorkspace crew={crew()} />
                    <NextUp routine={nextUp(routineList())} companion={row()} onChanged={() => void refetchRoutines()} />
                  </Show>
                </Match>
                <Match when={tab() === 'activity'}><ActivityTab companion={row()} /></Match>
                <Match when={tab() === 'files'}><FilesTab companion={row()} /></Match>
                <Match when={tab() === 'crew'}>
                  <CrewByWorkspace crew={crew()} />
                  <NextUp routine={nextUp(routineList())} companion={row()} onChanged={() => void refetchRoutines()} />
                </Match>
                <Match when={tab() === 'routines'}>
                  <RoutinesTab companion={row()} result={routines()} onChanged={() => void refetchRoutines()} />
                </Match>
                <Match when={tab() === 'memory'}><MemoryTab companion={row()} /></Match>
                <Match when={tab() === 'skills'}><SkillsTab companion={row()} /></Match>
                <Match when={tab() === 'rules'}><RulesTab companion={row()} data={rules} onShowChat={() => { if (!wide()) setTab('chat') }} /></Match>
                <Match when={tab() === 'decisions'}><DelegationsTab companion={row()} /></Match>
                <Match when={tab() === 'settings'}><SettingsTab companion={row()} /></Match>
              </Switch>
            </div>
          </aside>
        </Show>
      </div>
    </div>
  )
}

function RailTabs(props: { tabs: Array<{ id: RailTab; label: string; count?: number }>; value: RailTab; onChange: (tab: RailTab) => void }) {
  let root: HTMLDivElement | undefined
  const keys = (event: KeyboardEvent) => {
    const ids = props.tabs.map((row) => row.id)
    const index = ids.indexOf(props.value)
    const next = event.key === 'ArrowRight' ? (index + 1) % ids.length
      : event.key === 'ArrowLeft' ? (index - 1 + ids.length) % ids.length
        : event.key === 'Home' ? 0 : event.key === 'End' ? ids.length - 1 : -1
    if (next < 0) return
    event.preventDefault()
    props.onChange(ids[next]!)
    root?.querySelector<HTMLElement>(`[data-tab="${ids[next]}"]`)?.focus()
  }
  return (
    <div ref={(node) => { root = node }} role="tablist" aria-label="Companion panels" class="flex shrink-0 gap-0.5 overflow-x-auto border-b border-[var(--border-muted)] px-2 pt-2 scrollbar-thin" onKeyDown={keys}>
      <For each={props.tabs}>
        {(row) => (
          <button
            type="button"
            role="tab"
            data-tab={row.id}
            aria-selected={props.value === row.id}
            aria-controls="companion-rail-panel"
            aria-label={row.id === 'settings' ? 'Settings' : undefined}
            tabindex={props.value === row.id ? 0 : -1}
            class={`flex shrink-0 items-center gap-1 rounded-t-[7px] border-b-2 px-2.5 py-1.5 text-[12.5px] ${
              props.value === row.id ? 'border-[var(--accent)] text-[var(--text)]' : 'border-transparent text-[var(--text-muted)] hover:text-[var(--text)]'
            }`}
            onClick={() => props.onChange(row.id)}
          >
            {row.label}
            <Show when={(row.count ?? 0) > 0}>
              <span class="grid h-4 min-w-4 place-items-center rounded-full bg-[var(--warning)] px-1 text-[10px] font-semibold text-black">{row.count}</span>
            </Show>
          </button>
        )}
      </For>
    </div>
  )
}

// ---- Header -------------------------------------------------------------------------

type HeaderPopup = 'scope' | 'brain' | 'more' | null

/// Header (Revisions R3/R4): avatar, name and ★ lead. Scope ("Works
/// across…") and the brain live in ⋯; "Show workspace scope in companion
/// header" restores the "↔ All workspaces" pill.
function CompanionHeader(props: { companion: Companion; onEdit: () => void; onFind?: (button: HTMLButtonElement) => void }) {
  let moreButton: HTMLButtonElement | undefined
  let scopeButton: HTMLButtonElement | undefined
  const [popup, setPopup] = createSignal<HeaderPopup>(null)
  const details = () => companionPrefs.headerDetails()
  const toggle = (next: Exclude<HeaderPopup, null>) => setPopup((current) => (current === next ? null : next))
  const close = () => setPopup(null)
  const returnFocus = () => (details() ? scopeButton : moreButton)
  return (
    <header class="flex shrink-0 flex-wrap items-center gap-x-3 gap-y-2 border-b border-[var(--border-muted)] bg-[var(--panel)] px-4 py-2.5">
      <CompanionAvatar
        look={props.companion.look} shape={props.companion.shape} color={props.companion.color}
        state={companionRowState(props.companion)} class="h-[42px] w-[42px]"
      />
      <div class="min-w-0 flex-1">
        <h1 class="flex items-center gap-2 text-[16px] font-semibold">
          <span class="truncate">{props.companion.name}</span>
          <Show when={props.companion.lead}>
            <span class="shrink-0 rounded-full border border-[var(--border-muted)] px-2 py-px text-[10.5px] font-normal text-[var(--text-muted)]">★ lead</span>
          </Show>
        </h1>
        <Show when={props.companion.setup_state === 'pending'}>
          <SetupNote name={props.companion.name} />
        </Show>
      </div>
      <div class="relative flex flex-wrap items-center gap-2">
        <Show when={props.onFind}><ChatSearchButton onClick={button => props.onFind?.(button)} /></Show>
        <Show when={details()}>
          <button ref={(node) => { scopeButton = node }} type="button" class={pillClass(true)} aria-haspopup="dialog" aria-expanded={popup() === 'scope'} onClick={() => toggle('scope')}>
            ↔ {scopeLabel(props.companion)} <Icon name="chevronDown" class="h-3.5 w-3.5" />
          </button>
        </Show>
        <button
          ref={(node) => { moreButton = node }}
          type="button"
          class={pillClass()}
          aria-label="More actions"
          aria-haspopup="menu"
          aria-expanded={popup() === 'more'}
          onClick={() => toggle('more')}
        >
          ⋯
        </button>
        <button
          type="button"
          class="grid h-8 w-8 place-items-center rounded-[7px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]"
          aria-label="Close companion view"
          title="Close"
          onClick={() => companion.closeMain()}
        >
          <Icon name="close" class="h-4 w-4" />
        </button>
        <MoreMenu open={popup() === 'more'} onClose={close} trigger={() => moreButton} companion={props.companion} onEdit={props.onEdit} onOpen={(next) => setPopup(next)} />
        <ScopePopover open={popup() === 'scope'} onClose={close} trigger={returnFocus} companion={props.companion} />
        <BrainPopover open={popup() === 'brain'} onClose={close} trigger={() => moreButton} companion={props.companion} />
      </div>
    </header>
  )
}

const pillClass = (active = false) =>
  `flex h-8 items-center gap-1 rounded-full border px-3 text-[12.5px] hover:bg-[var(--accent-hover)] ${
    active ? 'border-[var(--accent)] text-[var(--text)]' : 'border-[var(--border-muted)] text-[var(--text-muted)]'
  }`

const scopeLabel = (row: Companion) =>
  row.scope === 'all' ? 'All workspaces' : `${row.scope_workspace_ids.length} ${row.scope_workspace_ids.length === 1 ? 'workspace' : 'workspaces'}`

function brainSummary(row: Companion): string {
  const provider = row.provider || 'claude'
  const options = store.providerModels(provider) ?? modelOptionsFor(provider)
  const modelName = options.find((option) => option.value === row.model)?.label ?? row.model
  const effort = row.effort ? effortLabel(row.effort) : ''
  return [providerLabel(provider), modelName, effort, row.speed === 'fast' ? 'Fast' : ''].filter(Boolean).join(' · ')
}

type PopoverProps = { open: boolean; onClose: () => void; trigger: () => HTMLElement | undefined; companion: Companion }

/// "Works across": where the companion can work (mockup's scope popover).
function ScopePopover(props: PopoverProps) {
  const workspaces = reachableWorkspaces
  const all = () => props.companion.scope === 'all'
  const selected = () => (all() ? workspaces().map((row) => row.workspace_id) : props.companion.scope_workspace_ids)
  const save = (scope: 'all' | 'selected', ids: string[]) => {
    if (scope === 'selected' && ids.length === 0) {
      store.setNotice('Pick at least one workspace, or choose All workspaces.')
      return
    }
    void companion.update(props.companion.id, { scope, scope_workspace_ids: scope === 'all' ? [] : ids })
  }
  const toggle = (id: string, on: boolean) => {
    const next = on ? [...new Set([...selected(), id])] : selected().filter((row) => row !== id)
    save('selected', next)
  }
  return (
    <Popover open={props.open} onClose={props.onClose} trigger={props.trigger} label={`Where can ${props.companion.name} work?`} class="top-full right-0 w-[300px]">
      <div class="px-2 pt-1 pb-1.5 text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]">WHERE CAN {props.companion.name.toUpperCase()} WORK?</div>
      <div role="radiogroup" aria-label="Scope">
        <button type="button" role="radio" aria-checked={all()} class="flex w-full items-center gap-2 rounded-[7px] px-2 py-1.5 text-left hover:bg-[var(--accent-hover)]" onClick={() => save('all', [])}>
          <Radio on={all()} /> <span class="flex-1">All workspaces</span><span class="text-[11.5px] text-[var(--text-subtle)]">{workspaces().length}</span>
        </button>
        <button type="button" role="radio" aria-checked={!all()} class="flex w-full items-center gap-2 rounded-[7px] px-2 py-1.5 text-left hover:bg-[var(--accent-hover)]" onClick={() => save('selected', selected())}>
          <Radio on={!all()} /> <span class="flex-1">Only selected</span>
        </button>
      </div>
      <ul class="flex max-h-48 flex-col gap-0.5 overflow-y-auto py-1 pr-1 pl-7 scrollbar-thin" aria-label="Workspaces">
        <For each={workspaces()}>
          {(row) => (
            <li>
              <label class="flex cursor-pointer items-center gap-2 rounded-[6px] px-1.5 py-1 text-[12.5px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)]">
                <input
                  type="checkbox"
                  class="h-3.5 w-3.5 cursor-pointer accent-[var(--accent)]"
                  checked={selected().includes(row.workspace_id)}
                  onChange={(event) => toggle(row.workspace_id, event.currentTarget.checked)}
                />
                <span class="truncate">{row.label}</span>
              </label>
            </li>
          )}
        </For>
      </ul>
      <div class="my-1 h-px bg-[var(--border-muted)]" />
      <div class="flex items-center gap-2 px-2 py-1.5">
        <span id={`scope-auto-${props.companion.id}`} class="flex-1">Include new workspaces automatically</span>
        <button
          type="button"
          role="switch"
          class="settings-switch"
          aria-checked={all()}
          aria-labelledby={`scope-auto-${props.companion.id}`}
          onClick={() => (all() ? save('selected', selected()) : save('all', []))}
        />
      </div>
      <p class="px-2 pb-1.5 select-text text-[11.5px] text-[var(--text-subtle)]">
        Outside its scope, {props.companion.name} has to ask first, and the request shows up in Needs you.
      </p>
    </Popover>
  )
}

/// Harness, model, effort and speed.
function BrainPopover(props: PopoverProps) {
  const [provider, setProvider] = createSignal(props.companion.provider)
  const [model, setModel] = createSignal(props.companion.model)
  const [effort, setEffort] = createSignal(props.companion.effort)
  const [speed, setSpeed] = createSignal(props.companion.speed)
  createEffect(on(() => props.open, (isOpen) => {
    if (!isOpen) return
    setProvider(props.companion.provider || 'claude')
    setModel(props.companion.model)
    setEffort(props.companion.effort)
    setSpeed(props.companion.speed)
  }))
  const unchanged = () => provider() === props.companion.provider && model() === props.companion.model &&
    effort() === props.companion.effort && speed() === props.companion.speed
  const save = async () => {
    if (!provider() || !model()) return
    const ok = await companion.update(props.companion.id, { provider: provider(), model: model(), effort: effort(), speed: speed() })
    const live = store.companionPane()
    if (ok && live && !store.paneWorking(live)) await store.updateThreadSettings(live, threadBrain(provider(), model(), effort(), speed()))
    if (ok) props.onClose()
  }
  return (
    <Popover open={props.open} onClose={props.onClose} trigger={props.trigger} label="Brain" class="top-full right-0 w-[340px] p-3">
      <Show when={props.open}>
        <BrainFields
          idPrefix={`brain-${props.companion.id}`}
          provider={provider()} model={model()} effort={effort()} speed={speed()}
          onProvider={setProvider} onModel={setModel} onEffort={setEffort} onSpeed={setSpeed}
          keepModel={Boolean(props.companion.model)}
        />
      </Show>
      <div class="mt-3 flex justify-end gap-2">
        <button type="button" class={BUTTON} onClick={() => props.onClose()}>Cancel</button>
        <button type="button" class={PRIMARY} disabled={companion.saving() || unchanged()} onClick={() => void save()}>Save</button>
      </div>
    </Popover>
  )
}

function Radio(props: { on: boolean }) {
  return (
    <span class={`grid h-3.5 w-3.5 shrink-0 place-items-center rounded-full border ${props.on ? 'border-[var(--accent)]' : 'border-[var(--text-subtle)]'}`} aria-hidden="true">
      <Show when={props.on}><span class="h-1.5 w-1.5 rounded-full bg-[var(--accent)]" /></Show>
    </span>
  )
}

/// "⋯": Works across…, Brain…, Edit, New conversation, Make lead, Delete.
function MoreMenu(props: PopoverProps & { onEdit: () => void; onOpen: (popup: HeaderPopup) => void }) {
  const [confirm, setConfirm] = createSignal(false)
  createEffect(on(() => props.open, () => setConfirm(false)))
  const item = 'flex w-full items-center gap-2 rounded-[7px] px-2.5 py-1.5 text-left hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40'
  return (
    <Popover open={props.open} onClose={props.onClose} trigger={props.trigger} label="Companion actions" role="menu" class="top-full right-0 w-[260px]">
      <Show
        when={!confirm()}
        fallback={
          <div class="p-1.5" role="none">
            <p class="mb-2 select-text text-[12.5px]">Delete {props.companion.name}? Its conversation and memory are deleted.</p>
            <div class="flex gap-2">
              <button type="button" role="menuitem" class={DANGER} disabled={companion.saving()} onClick={() => void companion.remove(props.companion.id).then((ok) => { if (ok) { props.onClose(); companion.closeMain() } })}>Delete</button>
              <button type="button" role="menuitem" class={BUTTON} onClick={() => setConfirm(false)}>Keep</button>
            </div>
          </div>
        }
      >
        <button type="button" role="menuitem" class={item} onClick={() => props.onOpen('scope')}>
          <span class="flex-1">Works across: {scopeLabel(props.companion)}…</span>
        </button>
        <button type="button" role="menuitem" class={item} onClick={() => props.onOpen('brain')}>
          <span class="min-w-0 flex-1 truncate">Brain: {brainSummary(props.companion)}…</span>
        </button>
        <div class="my-1 h-px bg-[var(--border-muted)]" role="none" />
        <button type="button" role="menuitem" class={item} onClick={() => { props.onClose(); props.onEdit() }}>Edit</button>
        <button type="button" role="menuitem" class={item} disabled={companion.saving()} onClick={() => { props.onClose(); void companion.startNewConversation(props.companion.id) }}>New conversation</button>
        <button type="button" role="menuitem" class={item} disabled={companion.saving()} onClick={() => { props.onClose(); void companion.update(props.companion.id, { lead: !props.companion.lead }) }}>
          {props.companion.lead ? 'Remove lead' : 'Make lead'}
        </button>
        <div class="my-1 h-px bg-[var(--border-muted)]" role="none" />
        <button type="button" role="menuitem" class={`${item} text-[var(--danger)]`} onClick={() => setConfirm(true)}>Delete…</button>
      </Show>
    </Popover>
  )
}

// ---- Body pieces ------------------------------------------------------------------

function ConversationMissing(props: { companion: Companion }) {
  return (
    <div class="flex flex-1 flex-col items-center justify-center gap-3 p-8 text-center text-[13px] text-[var(--text-muted)]" role="status">
      <CompanionAvatar look={props.companion.look} shape={props.companion.shape} color={props.companion.color} state="idle" class="h-20 w-20" />
      <p>{props.companion.thread_id ? 'Loading the conversation…' : `${props.companion.name} has no conversation yet.`}</p>
      <div class="flex gap-2">
        <button type="button" class={BUTTON} onClick={() => void companion.refresh()}>Check again</button>
        <button type="button" class={BUTTON} disabled={companion.saving()} onClick={() => void companion.startNewConversation(props.companion.id)}>Start a new conversation</button>
      </div>
    </div>
  )
}

/// A crew task card in the transcript: avatar, workspace chip, title and a
/// status dot (mockup's side pills).
function CrewCard(props: { entry: CrewEntry; owner: Companion }) {
  const state = () => {
    switch (props.entry.attention) {
      case 'needs_you': return 'waiting' as const
      case 'working': return 'working' as const
      case 'done': return 'done' as const
      case 'failed': return 'blocked' as const
      default: return 'idle' as const
    }
  }
  return (
    <button
      type="button"
      class="companion-ui flex w-full min-w-0 max-w-[640px] items-center gap-2 rounded-[10px] border border-[var(--border-muted)] bg-[var(--panel)] px-2.5 py-1.5 text-left text-[12.5px] hover:bg-[var(--accent-hover)]"
      title={`Open ${props.entry.title}`}
      onClick={() => void store.openChat(props.entry.workspace_id, props.entry.thread_id, props.entry.host).then((ok) => { if (ok) companion.closeMain() })}
    >
      <CompanionAvatar look={props.owner.look} shape={props.owner.shape} color={props.owner.color} state={state()} class="h-5 w-5" decorations={false} />
      <span class="shrink-0 rounded-[5px] bg-[var(--panel-alt)] px-1.5 py-px text-[11px] text-[var(--text-muted)]">▤ {placeLabel(props.entry)}</span>
      <b class="min-w-0 flex-1 truncate font-medium">{props.entry.title}</b>
      <span class="h-2 w-2 shrink-0 rounded-full" style={{ background: ATTENTION_DOT[props.entry.attention] }} aria-hidden="true" />
      <span class="shrink-0 text-[11.5px] text-[var(--text-subtle)]">{ATTENTION_LABEL[props.entry.attention]}</span>
    </button>
  )
}

/// "🧠 Remembered: <topic> → <text> · Undo" after a `remember` tool call.
const [undoneMemories, setUndoneMemories] = createSignal<ReadonlySet<string>>(new Set())

/// Chips for the R5 self tools; personality and profile edits open Memory.
/// R5 self-tool chips; since R10 they expand to show what changed (Memory
/// stays one click away inside the detail).
function SelfToolChipView(props: { message: Message; companion: Companion; pane: LivePane; onOpenMemory: () => void }) {
  const chip = createMemo(() => selfToolChip(props.message, props.companion.name))
  return (
    <Show when={chip()}>
      {(row) => (
        <Show
          when={row().kind !== 'setup_done'}
          fallback={<div class="companion-ui mt-1.5 w-fit rounded-full border border-[var(--border-muted)] bg-[var(--panel)] px-2.5 py-1 text-[12px]">{row().label}</div>}
        >
          <ChangeChip
            message={props.message}
            companion_id={props.companion.id}
            workspace_id={props.pane.workspace_id}
            thread_id={props.pane.thread_id}
            label={row().label}
            actions={[{ label: 'Open Memory', run: props.onOpenMemory }]}
          />
        </Show>
      )}
    </Show>
  )
}

/// R10 chips for `forget`, `set_autonomy`, `set_scope` and skill tools.
function ExtraChangeChipView(props: { message: Message; companion: Companion; pane: LivePane; onOpenMemory: () => void; onOpenSkills: () => void }) {
  const chip = createMemo(() => extraChangeChip(props.message))
  return (
    <Show when={chip()}>
      {(row) => (
        <ChangeChip
          message={props.message}
          companion_id={props.companion.id}
          workspace_id={props.pane.workspace_id}
          thread_id={props.pane.thread_id}
          label={row().label}
          actions={
            row().kind === 'forget' ? [{ label: 'Open Memory', run: props.onOpenMemory }]
              : row().kind === 'skill' ? [{ label: 'Open Skills', run: props.onOpenSkills }]
                : []
          }
        />
      )}
    </Show>
  )
}

/// "Setting up · <Name> is getting to know you" while onboarding is pending.
export function SetupNote(props: { name: string; class?: string }) {
  return (
    <p class={`flex items-center gap-1.5 select-text text-[11.5px] text-[var(--accent)] ${props.class ?? ''}`} role="status">
      <span class="h-1.5 w-1.5 shrink-0 animate-pulse rounded-full bg-[var(--accent)]" aria-hidden="true" />
      <span class="truncate">Setting up · {props.name} is getting to know you</span>
    </p>
  )
}

function RememberedChip(props: { message: Message; companion: Companion; pane: LivePane }) {
  const entry = createMemo(() => rememberedFromMessage(props.message))
  const action = useAction()
  const undone = () => Boolean(entry() && undoneMemories().has(entry()!.memory_id))
  const undo = () => {
    const current = entry()
    if (!current) return
    void action.run(() => undoMemory(call, props.companion.id, current.memory_id), 'Could not undo').then((ok) => {
      if (ok) setUndoneMemories((prev) => new Set([...prev, current.memory_id]))
    })
  }
  return (
    <Show when={entry()}>
      {(row) => (
        <ChangeChip
          message={props.message}
          companion_id={props.companion.id}
          workspace_id={props.pane.workspace_id}
          thread_id={props.pane.thread_id}
          dim={undone()}
          label={`${undone() ? 'Forgotten' : '🧠 Remembered'}: ${row().topic ? `${row().topic} → ` : ''}${row().text || 'a note'}`}
          content={
            <>
              <span aria-hidden="true">🧠 </span>
              {undone() ? 'Forgotten: ' : 'Remembered: '}
              <Show when={row().topic}><b>{row().topic}</b> → </Show>
              <span class={undone() ? 'line-through' : ''}>{row().text || 'a note'}</span>
            </>
          }
          trailing={
            <Show when={!undone()}>
              <button type="button" class="mt-1.5 shrink-0 text-[12px] text-[var(--accent)] underline underline-offset-2 disabled:cursor-default disabled:opacity-40" disabled={action.busy()} onClick={undo}>Undo</button>
            </Show>
          }
        />
      )}
    </Show>
  )
}

// ---- Needs you -----------------------------------------------------------------

/// Rows keep their place in the DOM while their data changes, so a poll never
/// takes the focus or closes an open confirmation.
function KeyedRows<T extends { key: string }>(props: { items: readonly T[]; children: (item: () => T) => JSX.Element }) {
  const keys = createMemo(() => props.items.map((item) => item.key), [], { equals: (a, b) => a.length === b.length && a.every((key, index) => key === b[index]) })
  return (
    <For each={keys()}>
      {(key) => {
        const first = untrack(() => props.items.find((item) => item.key === key)!)
        return props.children(createMemo<T>((last) => props.items.find((item) => item.key === key) ?? last, first))
      }}
    </For>
  )
}

/// What of the inbox belongs to one companion: its own cards, and approvals
/// in its conversation or its crew's.
function companionInbox(row: Companion, crew: CrewEntry[]): Pick<NeedsInbox, 'approvals' | 'decisions' | 'questions'> {
  const inbox = needs.inbox()
  const mine = (item: NeedsItem) => !item.runtime_id && (item.card.companion_id
    ? item.card.companion_id === row.id
    : item.card.thread_id === row.thread_id || crew.some((entry) => entry.workspace_id === item.card.workspace_id && entry.thread_id === item.card.thread_id))
  const cards = new Set(companionQuestions(inbox.questions.map((item) => item.card), row))
  return { approvals: inbox.approvals.filter(mine), decisions: inbox.decisions.filter(mine), questions: inbox.questions.filter((item) => cards.has(item.card)) }
}

const GROUP_TITLE = 'mt-1 text-[11px] font-semibold tracking-wide text-[var(--text-subtle)] first:mt-0'

function NeedsList(props: { inbox: Pick<NeedsInbox, 'approvals' | 'decisions' | 'questions'>; showOwner?: boolean; elsewhere?: boolean }) {
  const changed = () => { void needs.refreshLocal(); void questions.refreshRemote(); void companion.refresh() }
  const empty = () => props.inbox.approvals.length + props.inbox.decisions.length + props.inbox.questions.length === 0
  const card = (item: () => NeedsItem) => <NeedsCardView item={item()} onChanged={changed} showOwner={props.showOwner} />
  return (
    <div class="flex flex-col gap-2">
      <Show when={props.inbox.approvals.length > 0}>
        <h2 class={GROUP_TITLE}>APPROVALS</h2>
        <KeyedRows items={props.inbox.approvals}>{card}</KeyedRows>
      </Show>
      <Show when={props.inbox.questions.length + props.inbox.decisions.length > 0}>
        <h2 class={GROUP_TITLE}>QUESTIONS</h2>
        <KeyedRows items={props.inbox.questions}>{(item) => <QuestionCardView card={item().card} owner={props.showOwner} details />}</KeyedRows>
        <KeyedRows items={props.inbox.decisions}>{card}</KeyedRows>
      </Show>
      <Show when={empty() && !props.elsewhere}>
        <p class="py-6 text-center text-[12.5px] text-[var(--text-muted)]">Nothing needs you right now.</p>
      </Show>
      <Show when={needs.requestsUnsupported() && !companion.unavailable()}>
        <p class="cursor-text text-[11.5px] text-[var(--text-subtle)] select-text">Workspace requests and routine proposals need a newer Verde.</p>
      </Show>
    </div>
  )
}

function NeedsCardView(props: { item: NeedsItem; onChanged: () => void; showOwner?: boolean }) {
  const action = useAction()
  // Another machine's companions and chats are not in this client's lists.
  const remote = () => props.item.runtime_id
  const owner = () => (remote() ? undefined : companion.companions().find((row) => row.id === props.item.card.companion_id))
  const pane = (): LivePane | undefined =>
    remote() ? undefined : [...store.activePanes(), ...store.openPanes()].find((row) => row.kind === 'chat' && row.workspace_id === props.item.card.workspace_id && row.thread_id === props.item.card.thread_id)
  const done = (ok: boolean) => { if (ok) props.onChanged() }
  const openChat = () => void store.openChat(props.item.card.workspace_id, props.item.card.thread_id, remote() ? { runtime_id: remote(), label: props.item.host_label } : props.item.card.host).then((ok) => { if (ok) companion.closeMain() })
  const place = () => (remote() ? props.item.card.workspace_label || '' : placeLabel(props.item.card))
  const blocked = () => action.busy() || props.item.stale
  const canAnswer = () => Boolean(props.item.card.turn_id && props.item.card.call_id && (pane() || !props.item.card.pane_only))
  // Only the request this card shows: the daemon refuses an id that is over.
  const approve = (decision: 'approve' | 'deny') => {
    const { turn_id, call_id, pane_only } = props.item.card
    const live = pane()
    void action.run(async () => {
      if (live && (pane_only || sameApproval(store.pendingApproval(live), { turn_id, call_id }))) await store.resolveApproval(live, decision, { turn_id, call_id })
      else await answerApproval(questions.callFor(remote()), turn_id, call_id, decision)
      if (remote()) questions.retireNeed(remote(), props.item.card.key)
    }, 'Could not answer the approval').then(done)
  }
  const tone = () => 'var(--warning)'
  const name = () => owner()?.name ?? (remote() ? 'A companion' : 'Your companion')
  return (
    <section class="rounded-[10px] border bg-[var(--chat-black)] p-2.5 text-[12.5px]" style={{ 'border-color': `color-mix(in srgb, ${tone()} 55%, var(--border-muted))` }} aria-label={props.item.card.title || props.item.card.kind}>
      <div class="flex items-center gap-1.5 text-[12px] font-medium">
        <Show when={owner()} fallback={<span class="h-2 w-2 shrink-0 rounded-full" style={{ background: tone() }} aria-hidden="true" />}>
          {(row) => <CompanionAvatar look={row().look} shape={row().shape} color={row().color} state="idle" class="h-3.5 w-3.5" decorations={false} />}
        </Show>
        <Switch>
          <Match when={props.item.card.kind === 'approval'}>
            <span>Approval</span>
            <Show when={place()}><span class="rounded-[5px] bg-[var(--panel-alt)] px-1.5 text-[11px] text-[var(--text-muted)]">▤ {place()}</span></Show>
            <span class="min-w-0 truncate">{props.item.card.title}</span>
          </Match>
          <Match when={props.item.card.kind === 'workspace_request'}><span>{name()} wants a new workspace</span></Match>
          <Match when={props.item.card.kind === 'routine_proposal'}><span>{name()} proposes a routine</span></Match>
          <Match when={props.item.card.kind === 'self_change'}><span>{name()} wants to change its settings</span></Match>
          <Match when={props.item.card.kind === 'decision'}>
            <span>Decision</span>
            <Show when={place()}><span class="rounded-[5px] bg-[var(--panel-alt)] px-1.5 text-[11px] text-[var(--text-muted)]">▤ {place()}</span></Show>
            <span class="min-w-0 truncate">{props.item.card.title}</span>
          </Match>
        </Switch>
        <span class="flex-1" />
        <Show when={props.item.host_label}><span class="shrink-0 rounded-[5px] bg-[var(--panel-alt)] px-1.5 text-[11px] text-[var(--text-muted)]">on {props.item.host_label}</span></Show>
        <Show when={props.item.card.created_at_ms > 0}>
          <time class="shrink-0 text-[11px] font-normal text-[var(--text-subtle)]" dateTime={new Date(props.item.card.created_at_ms).toISOString()} title={new Date(props.item.card.created_at_ms).toLocaleString()}>{relativeTime(props.item.card.created_at_ms)}</time>
        </Show>
      </div>
      <Show when={props.item.card.kind === 'workspace_request'} fallback={
        <Show when={props.item.card.body}><p class={`mt-1 cursor-text select-text text-[var(--text)] ${props.item.card.kind === 'approval' ? 'whitespace-pre-wrap break-words' : ''}`}>{props.item.card.body}</p></Show>
      }>
        <p class="mt-1 cursor-text select-text">Access <b>{(remote() && props.item.card.workspace_label) || workspaceLabel(props.item.card.workspace_id)}</b>?</p>
      </Show>
      <Show when={props.item.card.meta}><p class="mt-0.5 cursor-text select-text text-[11.5px] text-[var(--text-subtle)]">{props.item.card.meta}</p></Show>
      <Show when={props.item.stale}><p class="mt-1 cursor-text text-[12px] text-[var(--warning)] select-text" role="status">{props.item.host_label ? `Can't reach ${props.item.host_label}.` : 'Reconnecting.'} This may be out of date.</p></Show>
      <div class="mt-2 flex flex-wrap gap-1.5">
        <Switch>
          {/* A paired machine only takes tool approvals from here. */}
          <Match when={remote() && props.item.card.kind !== 'approval'}>
            <button type="button" class={BUTTON} onClick={() => store.setNotice(`Open Verde on ${props.item.host_label} to answer.`)}>Open on host</button>
          </Match>
          <Match when={props.item.card.kind === 'approval'}>
            <Show when={!props.item.card.cut}>
              <button type="button" class={PRIMARY} disabled={blocked() || !canAnswer()} title={canAnswer() ? undefined : 'Open the chat to answer'} onClick={() => approve('approve')}>Approve</button>
            </Show>
            <button type="button" class={DANGER} disabled={blocked() || !canAnswer()} onClick={() => approve('deny')}>Deny</button>
            <button type="button" class={BUTTON} onClick={openChat}>Open chat</button>
          </Match>
          <Match when={props.item.card.kind === 'workspace_request'}>
            <button type="button" class={PRIMARY} disabled={blocked()} onClick={() => void action.run(() => resolveAccess(call, props.item.card.companion_id, props.item.card.request_id, 'allow_once'), 'Could not answer').then(done)}>Allow once</button>
            <button type="button" class={BUTTON} disabled={blocked()} onClick={() => void action.run(() => resolveAccess(call, props.item.card.companion_id, props.item.card.request_id, 'add'), 'Could not answer').then(done)}>Add to {name()}'s workspaces</button>
            <button type="button" class={DANGER} disabled={blocked()} onClick={() => void action.run(() => resolveAccess(call, props.item.card.companion_id, props.item.card.request_id, 'deny'), 'Could not answer').then(done)}>Deny</button>
          </Match>
          <Match when={props.item.card.kind === 'routine_proposal'}>
            <button type="button" class={PRIMARY} disabled={blocked()} onClick={() => void action.run(() => resolveRoutine(call, props.item.card.companion_id, props.item.card.schedule_id, true), 'Could not answer').then(done)}>Approve</button>
            <button type="button" class={DANGER} disabled={blocked()} onClick={() => void action.run(() => resolveRoutine(call, props.item.card.companion_id, props.item.card.schedule_id, false), 'Could not answer').then(done)}>Deny</button>
          </Match>
          <Match when={props.item.card.kind === 'self_change'}>
            <button type="button" class={PRIMARY} disabled={blocked()} onClick={() => void action.run(() => resolveSelfChange(call, props.item.card.companion_id, props.item.card.request_id || props.item.card.key, true), 'Could not answer').then(done)}>Approve</button>
            <button type="button" class={DANGER} disabled={blocked()} onClick={() => void action.run(() => resolveSelfChange(call, props.item.card.companion_id, props.item.card.request_id || props.item.card.key, false), 'Could not answer').then(done)}>Deny</button>
          </Match>
          <Match when={props.item.card.kind === 'decision'}>
            <Show when={props.item.card.workspace_id && props.item.card.thread_id} fallback={
              <button type="button" class={PRIMARY} onClick={() => { if (props.item.card.companion_id) void companion.select(props.item.card.companion_id); companion.openMain('companion') }}>Reply</button>
            }>
              <button type="button" class={PRIMARY} onClick={openChat}>Open</button>
            </Show>
            <button type="button" class={BUTTON} disabled={blocked()} onClick={() => void action.run(() => updateDecision(call, props.item.card.companion_id, props.item.card.decision_id || props.item.card.key, 'snooze', 2 * 60 * 60 * 1000), 'Could not snooze').then(done)}>Snooze 2h</button>
            <button type="button" class={DANGER} disabled={blocked()} onClick={() => void action.run(() => updateDecision(call, props.item.card.companion_id, props.item.card.decision_id || props.item.card.key, 'dismiss'), 'Could not dismiss').then(done)}>Dismiss</button>
          </Match>
        </Switch>
      </div>
    </section>
  )
}

/// Everything that waits for the user, on this machine and the paired ones.
/// Opening it changes nothing: each card is answered by its own controls.
function NeedsYouView() {
  needs.refresh()
  let list: HTMLDivElement | undefined
  let title: HTMLHeadingElement | undefined
  const inbox = needs.inbox
  const elsewhere = () => inbox().on_host.length > 0
  // From a cue's Answer: bring the card into view and start there.
  createEffect(() => {
    const target = needs.target()
    if (!target || !inbox().questions.some((item) => item.key === target.key)) return
    const card = [...(list?.querySelectorAll<HTMLElement>('[data-question-key]') ?? [])].find((node) => node.dataset.questionKey === target.key)
    if (!card) return
    needs.clearTarget()
    card.scrollIntoView({ block: 'start' })
    card.focus({ preventScroll: true })
  })
  // The effect above clears the target, so remember that there was one.
  const aimed = needs.target() !== null
  onMount(() => { if (!aimed && !document.activeElement?.closest('textarea, input')) title?.focus({ preventScroll: true }) })
  const close = () => {
    companion.closeMain()
    queueMicrotask(() => [...document.querySelectorAll<HTMLElement>('[data-needs-you-button]')].find((node) => node.offsetParent)?.focus())
  }
  return (
    <div
      class="flex min-h-0 flex-1 flex-col"
      onKeyDown={(event) => {
        // An open confirmation takes Escape first, and a draft is never dropped.
        if (event.key !== 'Escape' || event.defaultPrevented || event.isComposing) return
        event.preventDefault()
        event.stopPropagation()
        close()
      }}
    >
      <header class="flex shrink-0 items-center gap-2 border-b border-[var(--border-muted)] bg-[var(--panel)] px-4 py-3">
        <Icon name="inbox" class={`h-4 w-4 ${needs.total() > 0 ? 'text-[var(--warning)]' : 'text-[var(--text-subtle)]'}`} />
        <h1 ref={(node) => { title = node }} tabindex={-1} class="flex-1 text-[16px] font-semibold">Needs you</h1>
        <button type="button" class="grid h-8 w-8 place-items-center rounded-[7px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]" aria-label="Close" onClick={close}>
          <Icon name="close" class="h-4 w-4" />
        </button>
      </header>
      <div class="min-h-0 flex-1 overflow-y-auto p-4 scrollbar-thin">
        <div ref={(node) => { list = node }} class="mx-auto flex max-w-[720px] flex-col gap-2">
          <NeedsList inbox={inbox()} elsewhere={elsewhere()} showOwner />
          <For each={inbox().on_host}>
            {(host) => (
              <section class="flex flex-wrap items-center gap-2 rounded-[10px] border border-[var(--border-muted)] p-3 text-[13px]" aria-label={`Needs you on ${host.host_label}`}>
                <p class="min-w-0 flex-1 cursor-text select-text">
                  {host.count === 1 ? '1 thing needs you' : `${host.count} things need you`} on {host.host_label}.
                  <span class="block text-[12px] text-[var(--text-muted)]">Its Verde is too old to answer from here.</span>
                </p>
                <button type="button" class={BUTTON} onClick={() => store.setNotice(`Open Verde on ${host.host_label} to answer.`)}>Open on host</button>
              </section>
            )}
          </For>
          <For each={inbox().unreachable}>
            {(host) => (
              <p class="cursor-text text-[12px] text-[var(--text-muted)] select-text" role="status">
                {host.remote ? `Can't reach ${host.host_label} right now. Anything new there is missing here.` : 'Reconnecting. This list may be out of date.'}
              </p>
            )}
          </For>
        </div>
      </div>
    </div>
  )
}

// ---- Crew + next up ------------------------------------------------------------------

function CrewByWorkspace(props: { crew: CrewEntry[] }) {
  return (
    <div class="mt-4">
      <h2 class="mb-1.5 text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]">CREW BY WORKSPACE</h2>
      <Show when={props.crew.length > 0} fallback={<p class="text-[12.5px] text-[var(--text-muted)]">No crew chats yet.</p>}>
        <For each={crewByWorkspace(props.crew)}>
          {(group) => (
            <For each={group.rows}>
              {(row) => (
                <button
                  type="button"
                  class="flex w-full min-w-0 items-center gap-2 rounded-[7px] px-1 py-1 text-left text-[12.5px] hover:bg-[var(--accent-hover)]"
                  onClick={() => void store.openChat(row.workspace_id, row.thread_id, row.host).then((ok) => { if (ok || !row.host) companion.closeMain() })}
                >
                  <span class="shrink-0 rounded-[5px] bg-[var(--panel-alt)] px-1.5 py-px text-[11px] text-[var(--text-muted)]">{placeLabel(group)}</span>
                  <span class="min-w-0 flex-1 truncate">{row.title}</span>
                  <span class="h-2 w-2 shrink-0 rounded-full" style={{ background: ATTENTION_DOT[row.attention] }} title={ATTENTION_LABEL[row.attention]} />
                </button>
              )}
            </For>
          )}
        </For>
      </Show>
    </div>
  )
}

/// NEXT UP: the next routine run, with Stop and Redirect….
function NextUp(props: { routine: Routine | null; companion: Companion; onChanged: () => void }) {
  const action = useAction()
  const redirect = () => {
    const live = store.companionPane()
    if (!live || !props.routine) return
    store.setDraftFor(live, `About "${props.routine.name}": instead, `)
    store.requestComposerFocus()
  }
  return (
    <Show when={props.routine}>
      {(routine) => (
        <div class="mt-4">
          <h2 class="mb-1.5 text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]">NEXT UP</h2>
          <section class="rounded-[10px] border border-[color-mix(in_srgb,var(--accent)_45%,var(--border-muted))] bg-[var(--chat-black)] p-2.5 text-[12.5px]">
            <div class="flex items-center gap-1.5 text-[12px] font-medium">
              <CompanionAvatar look={props.companion.look} shape={props.companion.shape} color={props.companion.color} state="thinking" class="h-4 w-4" decorations={false} />
              Planned by {props.companion.name} · {relativeTime(routine().next_run_ms)}
            </div>
            <p class="mt-1 select-text">{routine().name}</p>
            <div class="mt-2 flex gap-1.5">
              <button type="button" class={BUTTON} disabled={action.busy()} onClick={() => void action.run(() => setRoutineEnabled(call, routine().id, false), 'Could not stop').then((ok) => { if (ok) props.onChanged() })}>Stop</button>
              <button type="button" class={BUTTON} disabled={!store.companionPane()} onClick={redirect}>Redirect…</button>
            </div>
          </section>
        </div>
      )}
    </Show>
  )
}

// ---- Activity -------------------------------------------------------------------------

function ActivityTab(props: { companion: Companion }) {
  const [events] = createResource(() => ({ id: props.companion.id, rev: store.companionsRevision() }), (key) => fetchActivity(call, key.id))
  return (
    <Switch fallback={<p class="text-[12.5px] text-[var(--text-muted)]" role="status">Loading activity…</p>}>
      <Match when={events()?.status === 'unsupported'}><p class="text-[12.5px] text-[var(--text-muted)]">Activity needs a newer Verde.</p></Match>
      <Match when={events()?.status === 'error'}><p class="text-[12.5px] text-[var(--warning)]" role="alert">Could not load activity.</p></Match>
      <Match when={events()?.status === 'ok'}>
        <ol class="flex flex-col gap-1.5" aria-label="Activity">
          <For each={events()?.status === 'ok' ? (events() as { status: 'ok'; value: ActivityEvent[] }).value : []} fallback={<li class="text-[12.5px] text-[var(--text-muted)]">Nothing yet.</li>}>
            {(event) => (
              <li class="rounded-[8px] px-1.5 py-1 text-[12.5px]">
                <div class="flex items-center gap-2 text-[11px] text-[var(--text-subtle)]">
                  <span>{activityLabel(event.kind)}</span>
                  <span class="flex-1" />
                  <time dateTime={new Date(event.ts_ms).toISOString()} title={new Date(event.ts_ms).toLocaleString()}>{relativeTime(event.ts_ms)}</time>
                </div>
                <p class="select-text">{event.summary}</p>
                <Show when={event.workspace_id && event.thread_id}>
                  <button type="button" class="text-[11.5px] text-[var(--accent)] hover:underline" onClick={() => void store.openChat(event.workspace_id, event.thread_id, event.host).then((ok) => { if (ok || !event.host) companion.closeMain() })}>
                    Open in {placeLabel(event)}
                  </button>
                </Show>
              </li>
            )}
          </For>
        </ol>
      </Match>
    </Switch>
  )
}

// ---- Routines --------------------------------------------------------------------------

function RoutinesTab(props: { companion: Companion; result: R2Read<Routine[]> | undefined; onChanged: () => void }) {
  const action = useAction()
  const list = () => (props.result?.status === 'ok' ? props.result.value : [])
  const proposals = () => list().filter((row) => row.state === 'proposed')
  const active = () => list().filter((row) => row.state !== 'proposed')
  const changed = (ok: boolean) => { if (ok) props.onChanged() }
  return (
    <div class="flex flex-col gap-3">
      <Show when={props.result?.status === 'error'}><p class="text-[12.5px] text-[var(--warning)]" role="alert">Could not load routines.</p></Show>
      <Show when={proposals().length > 0}>
        <h2 class="text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]">PROPOSED</h2>
        <For each={proposals()}>
          {(row) => (
            <section class="rounded-[10px] border border-[color-mix(in_srgb,var(--warning)_55%,var(--border-muted))] p-2.5 text-[12.5px]">
              <b>{row.name}</b> <span class="text-[var(--text-subtle)]">· {row.repeat}</span>
              <p class="mt-1 select-text text-[var(--text-muted)]">{row.prompt}</p>
              <div class="mt-2 flex gap-1.5">
                <button type="button" class={PRIMARY} disabled={action.busy()} onClick={() => void action.run(() => resolveRoutine(call, props.companion.id, row.id, true), 'Could not approve').then(changed)}>Approve</button>
                <button type="button" class={DANGER} disabled={action.busy()} onClick={() => void action.run(() => resolveRoutine(call, props.companion.id, row.id, false), 'Could not deny').then(changed)}>Deny</button>
              </div>
            </section>
          )}
        </For>
      </Show>
      <h2 class="text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]">ROUTINES</h2>
      <For each={active()} fallback={<p class="text-[12.5px] text-[var(--text-muted)]">No routines yet. Ask {props.companion.name} to set one up.</p>}>
        {(row) => (
          <section class="rounded-[10px] border border-[var(--border-muted)] p-2.5 text-[12.5px]">
            <div class="flex items-center gap-2">
              <b id={`routine-${row.id}`} class="min-w-0 flex-1 truncate">{row.name}</b>
              <button
                type="button"
                role="switch"
                class="settings-switch"
                aria-checked={row.enabled}
                aria-labelledby={`routine-${row.id}`}
                disabled={action.busy()}
                onClick={() => void action.run(() => setRoutineEnabled(call, row.id, !row.enabled), 'Could not update').then(changed)}
              />
            </div>
            <p class="mt-0.5 text-[11.5px] text-[var(--text-subtle)]">
              {row.repeat}{row.enabled && row.next_run_ms ? ` · next ${relativeTime(row.next_run_ms)}` : row.enabled ? '' : ' · off'}
            </p>
            <p class="text-[11.5px] text-[var(--text-subtle)]">
              {row.run_count > 0 ? `${row.run_count} ${row.run_count === 1 ? 'run' : 'runs'}` : 'Never ran'}
              {row.last_run_ms ? ` · last ${relativeTime(row.last_run_ms)}${row.last_status ? ` (${row.last_status})` : ''}` : ''}
            </p>
            <button type="button" class={`${BUTTON} mt-2`} disabled={action.busy()} onClick={() => void action.run(() => runRoutine(call, row.id), 'Could not run').then(changed)}>Run now</button>
          </section>
        )}
      </For>
    </div>
  )
}

// ---- Memory ----------------------------------------------------------------------------

type MemoryPage = { file: MemoryFile | null; label: string; body: string; fingerprint: string }

function MemoryTab(props: { companion: Companion }) {
  const [memory, { refetch }] = createResource(() => ({ id: props.companion.id, rev: store.companionsRevision() }), (key) => fetchMemory(call, key.id))
  const pages = createMemo<MemoryPage[]>(() => {
    const result = memory()
    if (result?.status !== 'ok') return []
    const value = result.value
    return [
      { file: 'soul', label: 'SOUL', body: value.soul, fingerprint: value.fingerprints.soul },
      { file: 'user', label: 'USER', body: value.user, fingerprint: value.fingerprints.user },
      { file: 'memory', label: 'MEMORY', body: value.memory, fingerprint: value.fingerprints.memory },
      ...value.topics.map((topic) => ({ file: `topics/${topic.name}` as MemoryFile, label: `topics/${topic.name}`, body: topic.body, fingerprint: topic.fingerprint })),
      ...value.journal.map((entry) => ({ file: null, label: `journal/${entry.date}`, body: entry.body, fingerprint: '' })),
    ]
  })
  const [page, setPage] = createSignal('SOUL')
  const current = () => pages().find((row) => row.label === page()) ?? pages()[0]
  const [editing, setEditing] = createSignal(false)
  const [draft, setDraft] = createSignal('')
  // The version the draft started from. A background read may bring a newer
  // file while the user types, so this never follows the page.
  const [base, setBase] = createSignal('')
  const [conflict, setConflict] = createSignal(false)
  let editor: HTMLTextAreaElement | undefined
  const action = useAction()
  const tooBig = () => new TextEncoder().encode(draft()).length > MEMORY_MAX_BYTES
  createEffect(on(page, () => setEditing(false)))
  const startEdit = (row: MemoryPage) => {
    setDraft(row.body)
    setBase(row.fingerprint)
    setConflict(false)
    setEditing(true)
  }
  const save = async () => {
    const row = current()
    if (!row?.file || tooBig()) return
    let refused = false
    const ok = await action.run(async () => {
      try {
        await writeMemory(call, props.companion.id, row.file!, draft(), base())
      } catch (error) {
        if (!isMemoryConflict(error)) throw error
        refused = true
      }
    }, 'Could not save memory')
    if (current()?.file !== row.file) return
    setConflict(refused)
    if (ok && !refused) {
      setEditing(false)
      void refetch()
    } else editor?.focus()
  }
  const reload = async () => {
    const file = current()?.file
    await refetch()
    const row = current()
    if (row?.file && row.file === file && memory()?.status === 'ok') startEdit(row)
    editor?.focus()
  }
  return (
    <Switch fallback={<p class="text-[12.5px] text-[var(--text-muted)]" role="status">Loading memory…</p>}>
      <Match when={memory()?.status === 'unsupported'}><p class="text-[12.5px] text-[var(--text-muted)]">Memory needs a newer Verde.</p></Match>
      <Match when={memory()?.status === 'error'}><p class="text-[12.5px] text-[var(--warning)]" role="alert">Could not load memory.</p></Match>
      <Match when={memory()?.status === 'ok'}>
        <label class="block text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]" for={`memory-page-${props.companion.id}`}>FILE</label>
        <select
          id={`memory-page-${props.companion.id}`}
          class="mt-1 w-full cursor-pointer rounded-[7px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2 py-1.5 text-[13px] outline-none focus:border-[var(--accent)]"
          value={current()?.label}
          onChange={(event) => setPage(event.currentTarget.value)}
        >
          <For each={pages()}>{(row) => <option value={row.label}>{row.label}</option>}</For>
        </select>
        <Show when={current()}>
          {(row) => (
            <Show
              when={editing()}
              fallback={
                <>
                  <pre class="mt-2 max-h-[50vh] min-h-[6rem] cursor-text overflow-auto whitespace-pre-wrap rounded-[8px] bg-[var(--chat-black)] p-2.5 font-[inherit] text-[12.5px] select-text">{stripMemoryMarkers(row().body) || 'Empty.'}</pre>
                  <Show when={rememberedEntries(row().body).length > 0}>
                    <h3 class="mt-3 text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]">REMEMBERED</h3>
                    <ul class="mt-1 flex flex-col gap-1">
                      <For each={rememberedEntries(row().body)}>
                        {(entry) => (
                          <li class="flex items-start gap-2 rounded-[8px] bg-[var(--chat-black)] px-2 py-1.5 text-[12.5px]">
                            <span aria-hidden="true">🧠</span>
                            <span class="min-w-0 flex-1 select-text">{entry.text}</span>
                            <button
                              type="button"
                              class="shrink-0 text-[12px] text-[var(--accent)] underline-offset-2 hover:underline disabled:cursor-default disabled:opacity-40"
                              disabled={action.busy()}
                              onClick={() => void action.run(() => undoMemory(call, props.companion.id, entry.memory_id), 'Could not undo').then((ok) => {
                                if (!ok) return
                                setUndoneMemories((prev) => new Set([...prev, entry.memory_id]))
                                void refetch()
                              })}
                            >
                              Undo
                            </button>
                          </li>
                        )}
                      </For>
                    </ul>
                  </Show>
                  <Show when={row().file}>
                    <button type="button" class={`${BUTTON} mt-2`} onClick={() => startEdit(row())}>Edit</button>
                  </Show>
                </>
              }
            >
              <textarea
                ref={(node) => { editor = node }}
                readOnly={action.busy()}
                class="mt-2 min-h-[12rem] w-full resize-y rounded-[8px] border border-[var(--border-muted)] bg-[var(--chat-black)] p-2.5 text-[12.5px] outline-none focus:border-[var(--accent)]"
                aria-label={`Edit ${row().label}`}
                value={draft()}
                onInput={(event) => setDraft(event.currentTarget.value)}
              />
              <Show when={tooBig()}><p class="text-[11.5px] text-[var(--warning)]" role="alert">Too long: memory files are capped at 64 KB.</p></Show>
              <Show when={conflict()}>
                <p class="mt-1 cursor-text select-text text-[11.5px] text-[var(--warning)]" role="alert">This file changed since you opened it, so it was not saved. Your draft is still here.</p>
                <button type="button" class={`${BUTTON} mt-1 text-[var(--warning)]`} disabled={action.busy()} onClick={() => void reload()}>Reload, drop my draft</button>
              </Show>
              <div class="mt-2 flex gap-1.5">
                <button type="button" class={PRIMARY} disabled={action.busy() || tooBig()} onClick={() => void save()}>Save</button>
                <button type="button" class={BUTTON} onClick={() => setEditing(false)}>Cancel</button>
              </div>
            </Show>
          )}
        </Show>
      </Match>
    </Switch>
  )
}

// ---- Settings (⚙︎) ------------------------------------------------------------------------

function SettingsTab(props: { companion: Companion }) {
  return (
    <div class="-m-3 flex min-h-0 flex-col">
      <Show when={props.companion.id} keyed>
        {(_id) => <CompanionEdit companion={props.companion} onDone={() => {}} />}
      </Show>
      <div class="border-t border-[var(--border-muted)] px-4 py-4 text-[13px]">
        <div class="flex items-start justify-between gap-3">
          <div>
            <span id={`freely-${props.companion.id}`}>May create routines freely</span>
            <p class="text-[12px] text-[var(--text-subtle)]">When off, new routines wait for your approval in Needs you.</p>
          </div>
          <button
            type="button"
            role="switch"
            class="settings-switch shrink-0"
            aria-checked={props.companion.routines_freely}
            aria-labelledby={`freely-${props.companion.id}`}
            disabled={companion.saving()}
            onClick={() => void companion.update(props.companion.id, { routines_freely: !props.companion.routines_freely })}
          />
        </div>
      </div>
    </div>
  )
}

