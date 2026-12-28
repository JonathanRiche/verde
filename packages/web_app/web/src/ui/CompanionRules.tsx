import { For, Show, createMemo, createResource, createSignal, type JSX } from 'solid-js'

import type { Companion } from '../lib/companion'
import { COMPANIONS_WORKSPACE_ID } from '../lib/companion_ids'
import { relativeTime } from '../lib/companion_r2'
import {
  chatChoices, deleteRule, fetchCommitments, fetchRules, ruleChipFromMessage, ruleFlags, ruleTextError, scopeLabel, sourceLabel,
  splitCommitments, updateCommitment, upsertRule, type Commitment, type Rule, type RuleDraft, type RulesRead, type ScopeLookup,
} from '../lib/companion_rules'
import { call, companion } from '../lib/companion_state'
import { store } from '../lib/store'
import type { Message } from '../lib/types'
import { ChangeChip } from './CompanionChangeDetail'

/// Companions v2, Revision R9: the companion panel's "Rules" tab (standing
/// rules, R9.1, and commitments, R9.3) and the inline "📌 Rule saved" chips.
/// Both sections hide when the daemon doesn't offer the RPCs.

const BUTTON = 'min-h-[28px] rounded-[7px] border border-[var(--border-muted)] px-2 text-[12px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40'
const PRIMARY = 'min-h-[28px] rounded-[7px] bg-[var(--accent)] px-2.5 text-[12px] font-medium text-black disabled:cursor-default disabled:opacity-40'
const DANGER = 'min-h-[28px] rounded-[7px] border border-[color-mix(in_srgb,var(--danger)_55%,var(--border-muted))] px-2 text-[12px] text-[var(--danger)] hover:bg-[color-mix(in_srgb,var(--danger)_12%,transparent)] disabled:cursor-default disabled:opacity-40'
const HEADING = 'text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]'
const PILL = 'shrink-0 rounded-full bg-[var(--panel-alt)] px-2 py-px text-[11px] text-[var(--text-muted)]'

const errorText = (error: unknown, fallback: string) => (error instanceof Error ? error.message : fallback)

/// Labels from the workspaces and threads the web has loaded.
export const scopeLookup: ScopeLookup = {
  workspaceLabel: (id) => store.workspaces().find((row) => row.workspace_id === id)?.label ?? null,
  threadTitle: (workspace_id, thread_id) =>
    store.workspaces().find((row) => row.workspace_id === workspace_id)?.threads?.find((row) => row.local_thread_id === thread_id)?.title ?? null,
}

const reachableWorkspaces = () =>
  store.workspaces().filter((row) => !row.archived && row.workspace_id !== COMPANIONS_WORKSPACE_ID)

/// Rules and commitments for one companion, refetched on the `companions`
/// change topic (companionsRevision) and after each mutation.
export function useCompanionRules(row: () => Companion) {
  const key = () => (store.connected() ? { id: row().id, rev: store.companionsRevision() } : null)
  const [rules, { refetch: refetchRules }] = createResource(key, (value) => fetchRules(call, value.id))
  const [commitments, { refetch: refetchCommitments }] = createResource(key, (value) => fetchCommitments(call, value.id))
  // Rules seen this session, so a "Rule removed" chip can still name its rule.
  const seen = new Map<string, Rule>()
  const ruleList = createMemo(() => {
    const result = rules()
    const list = result?.status === 'ok' ? result.value : []
    for (const rule of list) seen.set(rule.id, rule)
    return list
  })
  const known = (id: string) => ruleList().find((rule) => rule.id === id) ?? seen.get(id) ?? null
  const shown = (result: RulesRead<unknown> | undefined) => result !== undefined && result.status !== 'unsupported'
  return {
    rules,
    commitments,
    ruleList,
    known,
    rulesShown: () => shown(rules()),
    commitmentsShown: () => shown(commitments()),
    /// The tab exists once either list loaded (or failed for a real reason).
    available: () => shown(rules()) || shown(commitments()),
    refetch: () => { void refetchRules(); void refetchCommitments() },
  }
}

export type CompanionRules = ReturnType<typeof useCompanionRules>

/// Focuses the Rules tab content, and the given rule's row when present.
export function revealRule(rule_id?: string) {
  queueMicrotask(() => requestAnimationFrame(() => {
    const target = (rule_id && document.querySelector<HTMLElement>(`[data-rule-id="${CSS.escape(rule_id)}"]`)) ||
      document.getElementById('companion-rules-heading')
    target?.scrollIntoView({ block: 'nearest', behavior: 'smooth' })
    target?.focus({ preventScroll: true })
  }))
}

/// Scrolls a chat's transcript to one message and outlines it for a moment.
/// Older pages load ("Show earlier messages") until the message shows up;
/// false when it never does (the chat stays open).
export async function revealTranscriptMessage(thread_id: string, message_id: string): Promise<boolean> {
  const row = `[data-transcript-item="r:${CSS.escape(message_id)}"]`
  const frame = () => new Promise<void>((resolve) => requestAnimationFrame(() => resolve()))
  const deadline = Date.now() + 15_000
  let idleSince = Date.now()
  while (Date.now() < deadline) {
    await frame()
    const scrollers = [...document.querySelectorAll<HTMLElement>(`[data-chat-thread="${CSS.escape(thread_id)}"]`)]
    const node = scrollers.map((scroller) => scroller.querySelector<HTMLElement>(row)).find(Boolean)
    if (node) {
      node.scrollIntoView({ block: 'center', behavior: 'smooth' })
      const previous = { outline: node.style.outline, offset: node.style.outlineOffset, radius: node.style.borderRadius, tabindex: node.getAttribute('tabindex') }
      node.style.outline = '2px solid var(--accent)'
      node.style.outlineOffset = '4px'
      node.style.borderRadius = '10px'
      if (previous.tabindex === null) node.setAttribute('tabindex', '-1')
      node.focus({ preventScroll: true })
      window.setTimeout(() => {
        node.style.outline = previous.outline
        node.style.outlineOffset = previous.offset
        node.style.borderRadius = previous.radius
        if (previous.tabindex === null) node.removeAttribute('tabindex')
      }, 2500)
      return true
    }
    // Inside a folded companion ↔ crew exchange: open it first.
    const folded = scrollers.map((scroller) => scroller.querySelector<HTMLButtonElement>(`[data-exchange-messages~="${CSS.escape(message_id)}"] > button[aria-expanded="false"]`)).find(Boolean)
    if (folded) {
      folded.click()
      continue
    }
    const earlier = scrollers.map((scroller) => scroller.querySelector<HTMLButtonElement>('[data-show-earlier]')).find((button) => button && !button.disabled)
    if (earlier) {
      earlier.click()
      idleSince = Date.now()
      await new Promise((resolve) => window.setTimeout(resolve, 120))
    } else if (scrollers.length > 0 && Date.now() - idleSince > 2_500) {
      // Nothing earlier to load and the message isn't there.
      return false
    }
  }
  return false
}

// ---- Inline chip -------------------------------------------------------------------

/// "📌 Rule saved · <scope> — <text>" after an add/update/remove_rule tool row.
/// Since R10 it expands to show what changed; "Open rules" is in the detail.
export function RuleChipView(props: {
  message: Message; data: CompanionRules; onOpen: (rule_id: string) => void
  companion_id: string; workspace_id?: string; thread_id?: string
}) {
  const chip = createMemo(() => ruleChipFromMessage(props.message, scopeLookup, props.data.known))
  return (
    <Show when={chip()}>
      {(row) => (
        <ChangeChip
          message={props.message}
          companion_id={props.companion_id}
          workspace_id={props.workspace_id}
          thread_id={props.thread_id}
          label={row().label}
          actions={[{ label: 'Open rules', run: () => props.onOpen(row().rule_id) }]}
        />
      )}
    </Show>
  )
}

// ---- Rules tab ---------------------------------------------------------------------

export function RulesTab(props: { companion: Companion; data: CompanionRules; onShowChat: () => void }) {
  return (
    <div class="flex flex-col gap-4">
      <Show when={props.data.rulesShown()}>
        <RulesSection companion={props.companion} data={props.data} onShowChat={props.onShowChat} />
      </Show>
      <Show when={props.data.commitmentsShown()}>
        <CommitmentsSection companion={props.companion} data={props.data} />
      </Show>
    </div>
  )
}

function RulesSection(props: { companion: Companion; data: CompanionRules; onShowChat: () => void }) {
  const [editing, setEditing] = createSignal<string | null>(null) // rule id, or 'new'
  let addButton: HTMLButtonElement | undefined
  const result = () => props.data.rules()
  return (
    <section aria-labelledby="companion-rules-heading" class="flex flex-col gap-2">
      <div class="flex items-center gap-2">
        <h2 id="companion-rules-heading" tabindex="-1" class={`${HEADING} flex-1 outline-none`}>RULES</h2>
        <Show when={editing() !== 'new'}>
          <button ref={(node) => { addButton = node }} type="button" class={BUTTON} onClick={() => setEditing('new')}>+ Add rule</button>
        </Show>
      </div>
      <Show when={result()?.status === 'error'}>
        <p class="text-[12.5px] text-[var(--warning)]" role="alert">Could not load rules.</p>
      </Show>
      <Show when={editing() === 'new'}>
        <RuleEditor
          companion={props.companion}
          onDone={(saved) => {
            setEditing(null)
            if (saved) props.data.refetch()
            queueMicrotask(() => addButton?.focus())
          }}
        />
      </Show>
      <Show when={result()?.status === 'ok'}>
        <ul class="flex flex-col gap-2" aria-label="Rules">
          <For each={props.data.ruleList()} fallback={
            <li class="text-[12.5px] text-[var(--text-muted)]">No rules yet. Tell {props.companion.name} a lasting constraint, or add one here.</li>
          }>
            {(rule) => (
              <RuleRow
                rule={rule}
                companion={props.companion}
                editing={editing() === rule.id}
                onEdit={(on) => setEditing(on ? rule.id : null)}
                onChanged={() => props.data.refetch()}
                onShowChat={props.onShowChat}
              />
            )}
          </For>
        </ul>
      </Show>
    </section>
  )
}

function RuleRow(props: {
  rule: Rule
  companion: Companion
  editing: boolean
  onEdit: (on: boolean) => void
  onChanged: () => void
  onShowChat: () => void
}) {
  const [confirming, setConfirming] = createSignal(false)
  const [busy, setBusy] = createSignal(false)
  let editButton: HTMLButtonElement | undefined
  let deleteButton: HTMLButtonElement | undefined
  const flags = () => ruleFlags(props.rule)
  const time = () => relativeTime(props.rule.created_at_ms)
  const canOpenSource = () => Boolean(props.rule.source.workspace_id && props.rule.source.thread_id)
  const remove = async () => {
    setBusy(true)
    try {
      await deleteRule(call, props.companion.id, props.rule.id)
      props.onChanged()
    } catch (error) {
      store.setNotice(errorText(error, 'Could not delete the rule'))
      setBusy(false)
    }
  }
  const openSource = async () => {
    const { workspace_id, thread_id, message_id } = props.rule.source
    if (!workspace_id || !thread_id) return
    if (thread_id === props.companion.thread_id || workspace_id === COMPANIONS_WORKSPACE_ID) {
      // The companion's own conversation: show it.
      props.onShowChat()
    } else {
      if (!await store.openChat(workspace_id, thread_id)) return
      companion.closeMain()
    }
    // Then scroll to and outline the message, paging older history in.
    if (message_id && !await revealTranscriptMessage(thread_id, message_id)) {
      store.setNotice('Opened the chat. That message is no longer in it.')
    }
  }
  return (
    <li
      data-rule-id={props.rule.id}
      tabindex="-1"
      class="rounded-[10px] border border-[var(--border-muted)] p-2.5 text-[12.5px] outline-none"
    >
      <Show when={!props.editing} fallback={
        <RuleEditor
          companion={props.companion}
          rule={props.rule}
          onDone={(saved) => {
            props.onEdit(false)
            if (saved) props.onChanged()
            queueMicrotask(() => editButton?.focus())
          }}
        />
      }>
        <div class="flex items-center gap-1.5">
          <span class={`${PILL} min-w-0 truncate`} title={scopeLabel(props.rule, scopeLookup)}>
            {props.rule.scope === 'global' ? '◎' : props.rule.scope === 'workspace' ? '▤' : '💬'} {scopeLabel(props.rule, scopeLookup)}
          </span>
          <span class="flex-1" />
          <Show when={!confirming()} fallback={
            <span
              class="flex shrink-0 items-center gap-1"
              onKeyDown={(event) => {
                if (event.key !== 'Escape') return
                event.preventDefault()
                event.stopPropagation()
                setConfirming(false)
                queueMicrotask(() => deleteButton?.focus())
              }}
            >
              <button type="button" class={DANGER} disabled={busy()} ref={(node) => queueMicrotask(() => node.focus())} onClick={() => void remove()}>Delete rule</button>
              <button type="button" class={BUTTON} disabled={busy()} onClick={() => { setConfirming(false); queueMicrotask(() => deleteButton?.focus()) }}>Keep</button>
            </span>
          }>
            <button ref={(node) => { editButton = node }} type="button" class={BUTTON} aria-label={`Edit rule: ${props.rule.text}`} onClick={() => props.onEdit(true)}>Edit</button>
            <button ref={(node) => { deleteButton = node }} type="button" class={BUTTON} aria-label={`Delete rule: ${props.rule.text}`} onClick={() => setConfirming(true)}>Delete</button>
          </Show>
        </div>
        <p class="mt-1.5 cursor-text whitespace-pre-wrap break-words select-text">{props.rule.text}</p>
        <Show when={flags().length > 0}>
          <div class="mt-1.5 flex flex-wrap gap-1" aria-label="Flags">
            <For each={flags()}>{(flag) => <span class="rounded-full border border-[color-mix(in_srgb,var(--warning)_45%,var(--border-muted))] px-2 py-px text-[11px] text-[var(--warning)]">{flag}</span>}</For>
          </div>
        </Show>
        <Show
          when={canOpenSource()}
          fallback={<p class="mt-1 text-[11.5px] text-[var(--text-subtle)]">{sourceLabel(props.rule, time())}</p>}
        >
          <button
            type="button"
            class="mt-1 text-left text-[11.5px] text-[var(--text-subtle)] underline-offset-2 hover:text-[var(--text)] hover:underline"
            title={props.rule.created_at_ms ? new Date(props.rule.created_at_ms).toLocaleString() : undefined}
            onClick={() => void openSource()}
          >
            {sourceLabel(props.rule, time())}
          </button>
        </Show>
      </Show>
    </li>
  )
}

/// Inline editor for a new or existing rule. Escape cancels; Enter in the
/// text saves (rules are one line).
function RuleEditor(props: { companion: Companion; rule?: Rule; onDone: (saved: boolean) => void }) {
  const base = props.rule
  const initialScope = !base || base.scope === 'global' ? 'global'
    : base.scope === 'workspace' ? `workspace:${base.workspace_id ?? ''}` : 'thread'
  // The picked chat (scope = a chat), and the workspace the picker lists:
  // the last workspace chosen above, else every workspace.
  const [picked, setPicked] = createSignal<{ workspace_id: string; thread_id: string } | null>(
    base?.scope === 'thread' && base.workspace_id && base.thread_id ? { workspace_id: base.workspace_id, thread_id: base.thread_id } : null)
  const [pickerWorkspace, setPickerWorkspace] = createSignal<string | null>(base?.scope === 'global' ? null : base?.workspace_id ?? null)
  const [text, setText] = createSignal(base?.text ?? '')
  const [scope, setScope] = createSignal(initialScope)
  const [manualOnly, setManualOnly] = createSignal(base?.manual_only ?? false)
  const [noWatch, setNoWatch] = createSignal(base?.no_watch ?? false)
  const [noLink, setNoLink] = createSignal(base?.no_link ?? false)
  const [busy, setBusy] = createSignal(false)
  const [touched, setTouched] = createSignal(false)
  const problem = () => ruleTextError(text()) ?? (scope() === 'thread' && !picked() ? 'Pick the chat this rule is for.' : null)
  const id = `rule-edit-${base?.id ?? 'new'}`
  const workspaces = () => {
    const list = reachableWorkspaces()
    // Keep a workspace the rule already names even if it isn't listed here.
    if (base?.scope === 'workspace' && base.workspace_id && !list.some((row) => row.workspace_id === base.workspace_id)) {
      return [...list, { workspace_id: base.workspace_id, label: scopeLabel(base, scopeLookup) }]
    }
    return list
  }
  const save = async () => {
    setTouched(true)
    if (problem() || busy()) return
    const choice = scope()
    const draft: RuleDraft = {
      id: base?.id,
      scope: choice === 'global' ? 'global' : choice === 'thread' ? 'thread' : 'workspace',
      workspace_id: choice.startsWith('workspace:') ? choice.slice('workspace:'.length) : choice === 'thread' ? picked()?.workspace_id : null,
      thread_id: choice === 'thread' ? picked()?.thread_id : null,
      text: text(),
      manual_only: manualOnly(),
      no_watch: noWatch(),
      no_link: noLink(),
    }
    setBusy(true)
    try {
      await upsertRule(call, props.companion.id, draft)
      props.onDone(true)
    } catch (error) {
      store.setNotice(errorText(error, 'Could not save the rule'))
      setBusy(false)
    }
  }
  const checkbox = (label: string, value: () => boolean, set: (on: boolean) => void, hint?: string): JSX.Element => (
    <label class="flex cursor-pointer items-center gap-2 text-[12.5px]">
      <input type="checkbox" class="h-3.5 w-3.5 cursor-pointer accent-[var(--accent)]" checked={value()} onChange={(event) => set(event.currentTarget.checked)} />
      <span>{label}</span>
      <Show when={hint}><span class="text-[11px] text-[var(--text-subtle)]">{hint}</span></Show>
    </label>
  )
  return (
    <form
      class="flex flex-col gap-2 rounded-[10px] border border-[var(--accent)] p-2.5"
      aria-label={base ? 'Edit rule' : 'Add rule'}
      onSubmit={(event) => { event.preventDefault(); void save() }}
      onKeyDown={(event) => {
        if (event.key !== 'Escape') return
        event.preventDefault()
        event.stopPropagation()
        props.onDone(false)
      }}
    >
      <label class={HEADING} for={`${id}-text`}>RULE</label>
      <textarea
        id={`${id}-text`}
        ref={(node) => queueMicrotask(() => node.focus())}
        rows={2}
        class="w-full resize-y rounded-[7px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2 py-1.5 text-[12.5px] outline-none focus:border-[var(--accent)]"
        placeholder="e.g. Manual checks only for this project"
        value={text()}
        onInput={(event) => setText(event.currentTarget.value.replace(/[\r\n]+/g, ' '))}
        onKeyDown={(event) => {
          if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
            event.preventDefault()
            void save()
          }
        }}
        aria-invalid={touched() && Boolean(problem())}
        aria-describedby={touched() && problem() ? `${id}-error` : undefined}
      />
      <Show when={touched() && problem()}>
        <p id={`${id}-error`} class="text-[11.5px] text-[var(--warning)]" role="alert">{problem()}</p>
      </Show>
      <label class={HEADING} for={`${id}-scope`}>APPLIES TO</label>
      <select
        id={`${id}-scope`}
        class="w-full cursor-pointer rounded-[7px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2 py-1.5 text-[12.5px] outline-none focus:border-[var(--accent)]"
        value={scope()}
        onChange={(event) => {
          const value = event.currentTarget.value
          if (value.startsWith('workspace:')) setPickerWorkspace(value.slice('workspace:'.length))
          if (value === 'global') setPickerWorkspace(null)
          setScope(value)
        }}
      >
        <option value="global">Everywhere</option>
        <For each={workspaces()}>{(row) => <option value={`workspace:${row.workspace_id}`}>{row.label}</option>}</For>
        <option value="thread">{picked() ? `This chat only: ${scopeLabel({ scope: 'thread', ...picked()!, scope_label: base?.scope === 'thread' ? base.scope_label : '' }, scopeLookup)}` : 'A specific chat…'}</option>
      </select>
      <Show when={scope() === 'thread'}>
        <ChatPicker
          id={`${id}-chat`}
          companion={props.companion}
          workspace_id={pickerWorkspace()}
          picked={picked()}
          onPick={(choice) => { setPicked(choice); setPickerWorkspace(choice.workspace_id) }}
        />
      </Show>
      <fieldset class="flex flex-col gap-1">
        <legend class="sr-only">Flags</legend>
        {checkbox('Manual only', manualOnly, setManualOnly, '(also no watch)')}
        {checkbox('No watch', noWatch, setNoWatch)}
        {checkbox('No Crew link', noLink, setNoLink)}
      </fieldset>
      <div class="flex gap-1.5">
        <button type="submit" class={PRIMARY} disabled={busy()}>{base ? 'Save' : 'Add rule'}</button>
        <button type="button" class={BUTTON} disabled={busy()} onClick={() => props.onDone(false)}>Cancel</button>
      </div>
    </form>
  )
}

/// Searchable list of chats a rule can be scoped to: the companion's crew
/// chats, then recent chats in the chosen workspace. A combobox: Up/Down move,
/// Enter picks (without submitting the form), clicks pick too.
function ChatPicker(props: {
  id: string
  companion: Companion
  workspace_id: string | null
  picked: { workspace_id: string; thread_id: string } | null
  onPick: (choice: { workspace_id: string; thread_id: string }) => void
}) {
  const [query, setQuery] = createSignal('')
  const [active, setActive] = createSignal(0)
  const choices = createMemo(() => chatChoices({
    crew: companion.crewIndex().filter((row) => row.companion_id === props.companion.id),
    workspaces: store.workspaces(),
    workspace_id: props.workspace_id,
    query: query(),
    exclude_workspace_id: COMPANIONS_WORKSPACE_ID,
  }))
  const where = () => (props.workspace_id ? scopeLookup.workspaceLabel(props.workspace_id) || 'this workspace' : 'all workspaces')
  const isPicked = (row: { workspace_id: string; thread_id: string }) =>
    props.picked?.workspace_id === row.workspace_id && props.picked?.thread_id === row.thread_id
  const pick = (index: number) => {
    const row = choices()[index]
    if (!row) return
    setActive(index)
    props.onPick({ workspace_id: row.workspace_id, thread_id: row.thread_id })
  }
  return (
    <div class="flex flex-col gap-1">
      <label class="text-[11px] text-[var(--text-subtle)]" for={`${props.id}-search`}>
        Pick the chat: {props.companion.name}'s crew chats and recent chats in {where()}
      </label>
      <input
        id={`${props.id}-search`}
        type="search"
        role="combobox"
        aria-expanded="true"
        aria-controls={`${props.id}-list`}
        aria-activedescendant={choices().length > 0 ? `${props.id}-option-${Math.min(active(), choices().length - 1)}` : undefined}
        aria-autocomplete="list"
        autocomplete="off"
        class="w-full rounded-[7px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2 py-1.5 text-[12.5px] outline-none focus:border-[var(--accent)]"
        placeholder="Search chats"
        value={query()}
        onInput={(event) => { setQuery(event.currentTarget.value.replace(/[\u0000-\u001f\u007f]/g, '')); setActive(0) }}
        onKeyDown={(event) => {
          const count = choices().length
          if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
            event.preventDefault()
            if (count === 0) return
            setActive((index) => (event.key === 'ArrowDown' ? Math.min(index + 1, count - 1) : Math.max(index - 1, 0)))
            document.getElementById(`${props.id}-option-${active()}`)?.scrollIntoView({ block: 'nearest' })
          } else if (event.key === 'Enter' && !event.isComposing) {
            event.preventDefault()
            pick(Math.min(active(), count - 1))
          }
        }}
      />
      <ul id={`${props.id}-list`} role="listbox" aria-label="Chats" class="flex max-h-[220px] flex-col gap-0.5 overflow-y-auto">
        <For each={choices()} fallback={<li class="px-2 py-1 text-[12px] text-[var(--text-muted)]">{query() ? 'No chats match.' : 'No chats here yet.'}</li>}>
          {(row, index) => (
            <li
              id={`${props.id}-option-${index()}`}
              role="option"
              aria-selected={isPicked(row)}
              class={`flex cursor-pointer items-center gap-1.5 rounded-[7px] px-2 py-1 text-[12.5px] ${
                index() === active() ? 'bg-[var(--accent-hover)]' : 'hover:bg-[var(--accent-hover)]'
              } ${isPicked(row) ? 'text-[var(--text)]' : 'text-[var(--text-muted)]'}`}
              onMouseDown={(event) => event.preventDefault()}
              onClick={() => pick(index())}
            >
              <span class="w-3 shrink-0 text-[var(--accent)]">{isPicked(row) ? '✓' : ''}</span>
              <Show when={row.crew}><span class={PILL}>Crew</span></Show>
              <span class="min-w-0 flex-1 truncate">{row.title}</span>
              <Show when={row.where}><span class="shrink-0 truncate text-[11px] text-[var(--text-subtle)]">{row.where}</span></Show>
            </li>
          )}
        </For>
      </ul>
    </div>
  )
}

// ---- Commitments ---------------------------------------------------------------------

function CommitmentsSection(props: { companion: Companion; data: CompanionRules }) {
  const [showResolved, setShowResolved] = createSignal(false)
  const [busy, setBusy] = createSignal(false)
  const result = () => props.data.commitments()
  const split = createMemo(() => {
    const current = result()
    return splitCommitments(current?.status === 'ok' ? current.value : [])
  })
  const resolve = async (row: Commitment, status: 'done' | 'dropped' | 'open') => {
    if (busy()) return
    setBusy(true)
    try {
      await updateCommitment(call, props.companion.id, row.id, { status })
      props.data.refetch()
    } catch (error) {
      store.setNotice(errorText(error, 'Could not update the commitment'))
    } finally {
      setBusy(false)
    }
  }
  const where = (row: Commitment) => (row.workspace_id && row.workspace_id !== COMPANIONS_WORKSPACE_ID
    ? scopeLabel({ scope: row.thread_id ? 'thread' : 'workspace', workspace_id: row.workspace_id, thread_id: row.thread_id }, scopeLookup)
    : '')
  return (
    <section aria-labelledby="companion-commitments-heading" class="flex flex-col gap-2">
      <h2 id="companion-commitments-heading" class={HEADING}>COMMITMENTS</h2>
      <Show when={result()?.status === 'error'}>
        <p class="text-[12.5px] text-[var(--warning)]" role="alert">Could not load commitments.</p>
      </Show>
      <Show when={result()?.status === 'ok'}>
        <ul class="flex flex-col gap-1.5" aria-label="Open commitments">
          <For each={split().open} fallback={<li class="text-[12.5px] text-[var(--text-muted)]">No open promises.</li>}>
            {(row) => (
              <li class="rounded-[8px] bg-[var(--chat-black)] px-2 py-1.5 text-[12.5px]">
                <p class="cursor-text break-words select-text">{row.text}</p>
                <div class="mt-1 flex items-center gap-1.5">
                  <span class="min-w-0 flex-1 truncate text-[11px] text-[var(--text-subtle)]">
                    {[where(row), relativeTime(row.created_at_ms)].filter(Boolean).join(' · ')}
                  </span>
                  <button type="button" class={BUTTON} disabled={busy()} aria-label={`Done: ${row.text}`} onClick={() => void resolve(row, 'done')}>✓ Done</button>
                  <button type="button" class={BUTTON} disabled={busy()} aria-label={`Drop: ${row.text}`} onClick={() => void resolve(row, 'dropped')}>Drop</button>
                </div>
              </li>
            )}
          </For>
        </ul>
        <Show when={split().resolved.length > 0}>
          <button
            type="button"
            class="w-fit text-[12px] text-[var(--text-muted)] hover:text-[var(--text)]"
            aria-expanded={showResolved()}
            aria-controls="companion-commitments-resolved"
            onClick={() => setShowResolved((value) => !value)}
          >
            {showResolved() ? '▾' : '▸'} {split().resolved.length} resolved
          </button>
          <Show when={showResolved()}>
            <ul id="companion-commitments-resolved" class="flex flex-col gap-1" aria-label="Resolved commitments">
              <For each={split().resolved}>
                {(row) => (
                  <li class="flex items-start gap-2 px-2 py-1 text-[12px] text-[var(--text-muted)]">
                    <span class={`${PILL} mt-px`}>{row.status === 'done' ? 'Done' : 'Dropped'}</span>
                    <span class={`min-w-0 flex-1 cursor-text break-words select-text ${row.status === 'dropped' ? 'line-through' : ''}`}>{row.text}</span>
                    <span class="shrink-0 text-[11px] text-[var(--text-subtle)]">{relativeTime(row.resolved_at_ms || row.updated_at_ms)}</span>
                  </li>
                )}
              </For>
            </ul>
          </Show>
        </Show>
      </Show>
    </section>
  )
}
