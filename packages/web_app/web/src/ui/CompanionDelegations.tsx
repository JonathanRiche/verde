import { For, Show, createEffect, createResource, createSignal, on } from 'solid-js'

import type { Companion } from '../lib/companion'
import {
  DELEGATIONS_UNSUPPORTED, auditLabel, deleteDelegation, fetchAudit, fetchDelegations, labelError, reasonLabel, saveDelegation, typeLabel,
  type AuditEntry, type Delegation, type DelegationPatch,
} from '../lib/companion_delegations'
import { COMPANIONS_WORKSPACE_ID } from '../lib/companion_ids'
import { relativeTime } from '../lib/companion_r2'
import { call } from '../lib/companion_state'
import { questions } from '../lib/question_state'
import { store } from '../lib/store'

/// The companion panel's "Decisions" tab: which kinds of decisions the user
/// left to this companion for good, and what was decided, newest first.

const BUTTON = 'min-h-[28px] cursor-pointer rounded-[7px] border border-[var(--border-muted)] px-2 text-[12px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40'
const PRIMARY = 'min-h-[28px] cursor-pointer rounded-[7px] bg-[var(--accent)] px-2.5 text-[12px] font-medium text-black disabled:cursor-default disabled:opacity-40'
const DANGER = 'min-h-[28px] cursor-pointer rounded-[7px] border border-[color-mix(in_srgb,var(--danger)_55%,var(--border-muted))] px-2 text-[12px] text-[var(--danger)] hover:bg-[color-mix(in_srgb,var(--danger)_12%,transparent)] disabled:cursor-default disabled:opacity-40'
const FIELD = 'min-h-[30px] w-full rounded-[7px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2 text-[12.5px]'
const HEADING = 'text-[11px] font-semibold tracking-wide text-[var(--text-subtle)]'
const TEXT = 'cursor-text select-text'

const errorText = (error: unknown, fallback: string) => (error instanceof Error ? error.message : fallback)
/// The companions' own workspace is not a place the user knows.
const workspaceName = (row: { workspace_id: string; workspace_label: string }) => row.workspace_id === COMPANIONS_WORKSPACE_ID ? '' :
  row.workspace_label || store.workspaces().find((item) => item.workspace_id === row.workspace_id)?.label || row.workspace_id

export function DelegationsTab(props: { companion: Companion }) {
  return (
    <Show when={questions.delegation() !== false} fallback={<p class={`text-[12.5px] text-[var(--text-muted)] ${TEXT}`}>{DELEGATIONS_UNSUPPORTED}</p>}>
      <div class="flex flex-col gap-4">
        <PreferencesSection companion={props.companion} />
        <AuditSection companion={props.companion} />
      </div>
    </Show>
  )
}

function PreferencesSection(props: { companion: Companion }) {
  const [result, { refetch }] = createResource(
    () => (store.connected() ? { id: props.companion.id, rev: store.companionsRevision() } : null),
    (key) => fetchDelegations(call, key.id),
  )
  const [lastGood, setLastGood] = createSignal<Delegation[] | null>(null)
  createEffect(() => {
    const now = result.latest
    if (now?.status === 'ok') setLastGood(now.value)
  })
  const latest = () => result.latest
  const list = () => { const now = latest(); return now?.status === 'ok' ? now.value : (lastGood() ?? []) }
  // By ID: a refresh must not close an editor or a confirmation.
  const ids = () => list().map((row) => row.id)
  return (
    <section aria-labelledby="companion-decisions-heading" class="flex flex-col gap-2">
      <h2 id="companion-decisions-heading" class={HEADING}>DECIDES FOR YOU</h2>
      <Show when={latest()?.status === 'unsupported'}><p class={`text-[12.5px] text-[var(--text-muted)] ${TEXT}`}>{DELEGATIONS_UNSUPPORTED}</p></Show>
      <Show when={latest()?.status === 'error'}><p class={`text-[12.5px] text-[var(--warning)] ${TEXT}`} role="alert">Could not load what {props.companion.name} may decide.</p></Show>
      <Show when={latest()?.status === 'ok' || (latest()?.status === 'error' && lastGood() !== null)}>
        <ul class="flex flex-col gap-2" aria-label={`What ${props.companion.name} decides for you`}>
          <For each={ids()} fallback={
            <li class={`text-[12.5px] text-[var(--text-muted)] ${TEXT}`}>Nothing yet. Tick “Remember for similar decisions” when you let {props.companion.name} decide a question.</li>
          }>
            {(id) => <Show when={list().find((row) => row.id === id)}>{(row) => <DelegationRow row={row()} onChanged={() => void refetch()} />}</Show>}
          </For>
        </ul>
      </Show>
    </section>
  )
}

function DelegationRow(props: { row: Delegation; onChanged: () => void }) {
  const [mode, setMode] = createSignal<'view' | 'edit' | 'confirm'>('view')
  // Snapshot the row at edit start so a background refresh cannot silently
  // replace the revision underneath unsaved edits and overwrite another device.
  const [editBase, setEditBase] = createSignal<Delegation | null>(null)
  const [busy, setBusy] = createSignal(false)
  const [error, setError] = createSignal<string | null>(null)
  let edit: HTMLButtonElement | undefined
  let remove: HTMLButtonElement | undefined
  const back = (button: () => HTMLButtonElement | undefined) => { setMode('view'); setEditBase(null); setError(null); queueMicrotask(() => button()?.focus()) }
  const run = async (action: () => Promise<unknown>, fallback: string) => {
    if (busy()) return false
    setBusy(true)
    setError(null)
    try {
      await action()
      return true
    } catch (reason) {
      setError(errorText(reason, fallback))
      return false
    } finally {
      setBusy(false)
      props.onChanged()
    }
  }
  const save = (patch: DelegationPatch, base: Delegation = props.row) => run(() => saveDelegation(call, base, patch), 'Could not save the preference')
  return (
    <li class="rounded-[10px] border border-[var(--border-muted)] p-2.5 text-[12.5px]">
      <Show when={mode() !== 'edit'} fallback={
        <DelegationEditor row={editBase() ?? props.row} busy={busy()} onCancel={() => back(() => edit)} onSave={(patch) => void save(patch, editBase() ?? props.row).then((ok) => { if (ok) back(() => edit) })} />
      }>
        <div class="flex items-center gap-2">
          <span id={`delegation-${props.row.id}`} class={`min-w-0 flex-1 font-medium break-words ${TEXT}`}>{typeLabel(props.row)}</span>
          <button
            type="button"
            role="switch"
            class="settings-switch"
            aria-checked={props.row.enabled}
            aria-labelledby={`delegation-${props.row.id}`}
            disabled={busy()}
            onClick={() => void save({ enabled: !props.row.enabled })}
          />
        </div>
        <p class={`mt-0.5 text-[11.5px] text-[var(--text-subtle)] ${TEXT}`}>
          In {workspaceName(props.row)}{props.row.enabled ? '' : ' · off, asks you'}{props.row.created_at_ms ? ` · since ${relativeTime(props.row.created_at_ms)}` : ''}
        </p>
        <Show when={mode() === 'confirm'} fallback={
          <div class="mt-2 flex gap-1.5">
            <button ref={(node) => { edit = node }} type="button" class={BUTTON} disabled={busy()} aria-label={`Edit: ${typeLabel(props.row)}`} onClick={() => { setEditBase(props.row); setMode('edit') }}>Edit</button>
            <button ref={(node) => { remove = node }} type="button" class={BUTTON} disabled={busy()} aria-label={`Revoke: ${typeLabel(props.row)}`} onClick={() => setMode('confirm')}>Revoke</button>
          </div>
        }>
          <div
            class="mt-2 flex gap-1.5"
            onKeyDown={(event) => {
              if (event.key !== 'Escape') return
              event.preventDefault()
              event.stopPropagation()
              back(() => remove)
            }}
          >
            <button ref={(node) => queueMicrotask(() => node.focus())} type="button" class={DANGER} disabled={busy()} onClick={() => void run(() => deleteDelegation(call, props.row), 'Could not remove the preference')}>Revoke for good</button>
            <button type="button" class={BUTTON} disabled={busy()} onClick={() => back(() => remove)}>Keep</button>
          </div>
        </Show>
      </Show>
      <Show when={error()}><p class={`mt-1.5 text-[12px] text-[var(--danger)] ${TEXT}`} role="alert">{error()}</p></Show>
    </li>
  )
}

/// The name and the workspace. What kind of decision it is stays fixed: that
/// came from the question the user answered.
function DelegationEditor(props: { row: Delegation; busy: boolean; onSave: (patch: DelegationPatch) => void; onCancel: () => void }) {
  const [label, setLabel] = createSignal(typeLabel(props.row))
  const [workspace, setWorkspace] = createSignal(props.row.workspace_id)
  const others = () => store.workspaces().filter((row) => !row.archived && row.workspace_id !== COMPANIONS_WORKSPACE_ID && row.workspace_id !== props.row.workspace_id)
  const problem = () => labelError(label())
  return (
    <form
      class="flex flex-col gap-2"
      onSubmit={(event) => {
        event.preventDefault()
        if (problem() || props.busy) return
        // A preference for another machine stays there until it moves here.
        props.onSave({ label: label(), ...(workspace() === props.row.workspace_id ? {} : { workspace_id: workspace(), runtime_id: questions.runtimeId() }) })
      }}
      onKeyDown={(event) => {
        if (event.key !== 'Escape' || event.isComposing) return
        event.preventDefault()
        event.stopPropagation()
        props.onCancel()
      }}
    >
      <label class="flex flex-col gap-1 text-[11.5px] text-[var(--text-muted)]">Name
        <input ref={(node) => queueMicrotask(() => node.focus())} class={`${FIELD} cursor-text text-[var(--text)]`} value={label()} aria-invalid={Boolean(problem())} onInput={(event) => setLabel(event.currentTarget.value)} />
      </label>
      <label class="flex flex-col gap-1 text-[11.5px] text-[var(--text-muted)]">Workspace
        <select class={`${FIELD} cursor-pointer text-[var(--text)]`} value={workspace()} onChange={(event) => setWorkspace(event.currentTarget.value)}>
          <option value={props.row.workspace_id}>{workspaceName(props.row)}</option>
          <For each={others()}>{(row) => <option value={row.workspace_id}>{row.label}</option>}</For>
        </select>
      </label>
      <Show when={problem()}><p class={`text-[12px] text-[var(--danger)] ${TEXT}`} role="alert">{problem()}</p></Show>
      <div class="flex gap-1.5">
        <button type="submit" class={PRIMARY} disabled={props.busy || Boolean(problem())}>Save</button>
        <button type="button" class={BUTTON} disabled={props.busy} onClick={() => props.onCancel()}>Cancel</button>
      </div>
    </form>
  )
}

function AuditSection(props: { companion: Companion }) {
  const [rows, setRows] = createSignal<AuditEntry[]>([])
  const [more, setMore] = createSignal(false)
  const [state, setState] = createSignal<'loading' | 'ok' | 'error' | 'unsupported'>('loading')
  const [busy, setBusy] = createSignal(false)
  let request = 0
  /// `older` appends; otherwise the newest page replaces or refreshes the list.
  const load = async (older: boolean) => {
    const mine = ++request
    setBusy(true)
    const read = await fetchAudit(call, props.companion.id, older ? rows().at(-1) : undefined)
    if (mine !== request) return
    setBusy(false)
    if (read.status !== 'ok') { setState(read.status); return }
    setState('ok')
    const known = rows()
    const fresh = read.value.items
    const ids = new Set(fresh.map((row) => row.id))
    // New entries join on top without folding the pages already opened.
    const joins = !older && known.some((row) => ids.has(row.id))
    if (older) setRows([...known, ...fresh.filter((row) => !known.some((item) => item.id === row.id))])
    else setRows(joins ? [...fresh, ...known.filter((row) => !ids.has(row.id))] : fresh)
    if (!joins || known.length <= fresh.length) setMore(read.value.has_more)
  }
  createEffect(on(() => props.companion.id, () => { setRows([]); setMore(false); setState('loading') }))
  createEffect(on(() => [props.companion.id, store.connected() ? store.companionsRevision() : null] as const, ([, revision]) => { if (revision !== null) void load(false) }))
  return (
    <section aria-labelledby="companion-audit-heading" class="flex flex-col gap-2">
      <h2 id="companion-audit-heading" class={HEADING}>DECISION LOG</h2>
      <Show when={state() === 'loading'}><p class="text-[12.5px] text-[var(--text-muted)]" role="status">Loading the log…</p></Show>
      <Show when={state() === 'error'}>
        <p class={`text-[12.5px] text-[var(--warning)] ${TEXT}`} role="alert">Could not load the log.</p>
        <button type="button" class={`${BUTTON} self-start`} disabled={busy()} onClick={() => void load(false)}>Try again</button>
      </Show>
      <Show when={state() === 'ok' || rows().length > 0}>
        <ol class="flex flex-col gap-2" aria-label="Decision log">
          <For each={rows()} fallback={<li class={`text-[12.5px] text-[var(--text-muted)] ${TEXT}`}>Nothing decided yet.</li>}>
            {(row) => (
              <li class="px-1 text-[12.5px]">
                <div class="flex items-center gap-2 text-[11px] text-[var(--text-subtle)]">
                  <span class={`min-w-0 flex-1 ${TEXT}`}>{[auditLabel(row.event, props.companion.name), workspaceName(row)].filter(Boolean).join(' · ')}</span>
                  <Show when={row.created_at_ms > 0}><time dateTime={new Date(row.created_at_ms).toISOString()} title={new Date(row.created_at_ms).toLocaleString()}>{relativeTime(row.created_at_ms)}</time></Show>
                </div>
                <Show when={row.title || row.decision_type}><p class={`break-words ${TEXT}`}>{row.title || typeLabel(row)}</p></Show>
                <Show when={row.summary}><p class={`break-words text-[var(--text-muted)] ${TEXT}`}>{row.summary}</p></Show>
                <Show when={row.reason}><p class={`text-[11.5px] text-[var(--text-subtle)] ${TEXT}`}>{reasonLabel(row.reason)}</p></Show>
              </li>
            )}
          </For>
        </ol>
      </Show>
      <Show when={more()}>
        <button type="button" class={`${BUTTON} self-start`} disabled={busy()} onClick={() => void load(true)}>{busy() ? 'Loading…' : 'Show older'}</button>
      </Show>
    </section>
  )
}
