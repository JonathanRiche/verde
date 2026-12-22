import { For, Match, Show, Switch, createEffect, createMemo, createResource, createSignal, on, onCleanup } from 'solid-js'

import type { Companion } from '../lib/companion'
import {
  SKILL_MAX_BYTES, fetchSkills, readSkill, removeSkill, saveSkillDraft, skillProblemLabel, utf8ByteLength,
  type CompanionSkill, type OpenedSkill,
} from '../lib/companion_r2'
import { call } from '../lib/companion_state'
import { store } from '../lib/store'

/// Companion Skills tab: lists private skills, reads full SKILL.md content,
/// edits with UTF-8 byte cap + conflict-safe fingerprint saves, and removes
/// with confirmation.

const FOCUS = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent)]'
const BUTTON = `min-h-[32px] cursor-pointer rounded-[7px] border border-[var(--border-muted)] px-2.5 text-[12.5px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40 ${FOCUS}`
const PRIMARY = `min-h-[32px] cursor-pointer rounded-[7px] bg-[var(--accent)] px-2.5 text-[12.5px] font-medium text-black disabled:cursor-default disabled:opacity-40 ${FOCUS}`
const DANGER = `min-h-[32px] cursor-pointer rounded-[7px] border border-[color-mix(in_srgb,var(--danger)_55%,var(--border-muted))] px-2.5 text-[12.5px] text-[var(--danger)] hover:bg-[color-mix(in_srgb,var(--danger)_12%,transparent)] disabled:cursor-default disabled:opacity-40 ${FOCUS}`

export function SkillsTab(props: { companion: Companion }) {
  const [skills, { refetch }] = createResource(
    () => ({ id: props.companion.id, rev: store.companionsRevision() }),
    (key) => fetchSkills(call, key.id),
  )

  const [selectedName, setSelectedName] = createSignal<string | null>(null)
  const [opened, setOpened] = createSignal<OpenedSkill | null>(null)
  const [loadingSkill, setLoadingSkill] = createSignal(false)
  const [readError, setReadError] = createSignal<string | null>(null)

  const [editing, setEditing] = createSignal(false)
  const [draft, setDraft] = createSignal('')
  const [baseFingerprint, setBaseFingerprint] = createSignal('')
  const [saving, setSaving] = createSignal(false)
  const [reloading, setReloading] = createSignal(false)
  const [conflict, setConflict] = createSignal(false)
  const [saveError, setSaveError] = createSignal<string | null>(null)

  const [confirmRemove, setConfirmRemove] = createSignal(false)
  const [removing, setRemoving] = createSignal(false)
  const [removeError, setRemoveError] = createSignal<string | null>(null)
  const [notice, setNotice] = createSignal<string | null>(null)

  let loadTicket = 0

  // Reset only when switching to a different companion; never on background list refresh.
  createEffect(on(() => props.companion.id, () => {
    loadTicket += 1
    setSelectedName(null)
    setOpened(null)
    setLoadingSkill(false)
    setReadError(null)
    setEditing(false)
    setDraft('')
    setBaseFingerprint('')
    setConflict(false)
    setSaveError(null)
    setConfirmRemove(false)
    setRemoveError(null)
    setNotice(null)
  }, { defer: true }))

  const list = createMemo<CompanionSkill[]>(() => {
    const result = skills()
    return result?.status === 'ok' ? result.value.skills : []
  })

  const selectedRow = createMemo<CompanionSkill | null>(() => {
    const name = selectedName()
    return name ? (list().find((row) => row.name === name) ?? null) : null
  })

  const tooBig = createMemo(() => utf8ByteLength(draft()) > SKILL_MAX_BYTES)

  const openSkill = async (name: string) => {
    const ticket = ++loadTicket
    setSelectedName(name)
    setOpened(null)
    setLoadingSkill(true)
    setReadError(null)
    setEditing(false)
    setConflict(false)
    setSaveError(null)
    setConfirmRemove(false)
    setRemoveError(null)
    setNotice(null)

    const result = await readSkill(call, props.companion.id, name)
    if (ticket !== loadTicket) return
    setLoadingSkill(false)
    if (result.status === 'ok') {
      setOpened(result.value)
    } else if (result.status === 'unsupported') {
      setReadError('Skills need a newer Verde.')
    } else {
      setReadError(result.message)
    }
  }

  const startEdit = () => {
    const current = opened()
    if (!current) return
    setDraft(current.content)
    setBaseFingerprint(current.fingerprint)
    setConflict(false)
    setSaveError(null)
    setConfirmRemove(false)
    setEditing(true)
  }

  const reloadSkill = async () => {
    const name = selectedName()
    if (!name || reloading() || saving()) return
    const ticket = ++loadTicket
    setReloading(true)
    setSaveError(null)
    const result = await readSkill(call, props.companion.id, name)
    if (ticket !== loadTicket) return
    setReloading(false)
    if (result.status === 'ok') {
      setOpened(result.value)
      setDraft(result.value.content)
      setBaseFingerprint(result.value.fingerprint)
      setConflict(false)
      setSaveError(null)
    } else if (result.status === 'unsupported') {
      setSaveError('Skills need a newer Verde.')
    } else {
      setSaveError(result.message)
    }
  }

  const save = async () => {
    const name = selectedName()
    if (!name || saving() || tooBig()) return
    setSaving(true)
    setConflict(false)
    setSaveError(null)
    const outcome = await saveSkillDraft(call, props.companion.id, name, draft(), baseFingerprint())
    setSaving(false)
    if (outcome.status === 'saved') {
      const current = opened()
      setOpened({
        name: outcome.result.name || name,
        path: current?.path ?? '',
        legacy: false,
        content: draft(),
        fingerprint: outcome.result.fingerprint,
      })
      setBaseFingerprint(outcome.result.fingerprint)
      setEditing(false)
      setConflict(false)
      setSaveError(null)
      void refetch()
      return
    }
    if (outcome.status === 'conflict') {
      setConflict(true)
      setSaveError(outcome.message)
      return
    }
    setSaveError(outcome.message)
  }

  const confirmDelete = async () => {
    const name = selectedName()
    if (!name || removing()) return
    setRemoving(true)
    setRemoveError(null)
    try {
      const result = await removeSkill(call, props.companion.id, name)
      setConfirmRemove(false)
      setEditing(false)
      setSelectedName(null)
      setOpened(null)
      setReadError(null)
      if (result.legacy_remains) {
        setNotice(`An older copy of ${name} is now in use.`)
      } else {
        setNotice(null)
      }
      void refetch()
    } catch (error) {
      setRemoveError(error instanceof Error ? error.message : 'Could not remove skill')
    } finally {
      setRemoving(false)
    }
  }

  const backToList = () => {
    loadTicket += 1
    setConfirmRemove(false)
    setRemoveError(null)
    setEditing(false)
    setConflict(false)
    setSaveError(null)
    setReloading(false)
    setSelectedName(null)
    setOpened(null)
    setLoadingSkill(false)
    setReadError(null)
  }

  const closeTopLayer = (): boolean => {
    if (confirmRemove()) {
      setConfirmRemove(false)
      setRemoveError(null)
      return true
    }
    if (editing()) {
      setEditing(false)
      setConflict(false)
      setSaveError(null)
      return true
    }
    if (selectedName()) {
      backToList()
      return true
    }
    return false
  }

  // Escape closes the topmost layer within the Skills tab.
  createEffect(() => {
    if (!selectedName()) return
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return
      if (closeTopLayer()) {
        event.preventDefault()
        event.stopPropagation()
      }
    }
    window.addEventListener('keydown', onKeyDown, true)
    onCleanup(() => window.removeEventListener('keydown', onKeyDown, true))
  })

  const otherFilesWarning = () => {
    const count = selectedRow()?.other_files ?? 0
    if (count <= 0) return ''
    return count === 1
      ? ' 1 other file in its folder will be deleted too.'
      : ` ${count} other files in its folder will be deleted too.`
  }

  return (
    <Switch fallback={<p class="text-[12.5px] text-[var(--text-muted)]" role="status">Loading skills…</p>}>
      <Match when={skills()?.status === 'unsupported'}>
        <p class="text-[12.5px] text-[var(--text-muted)]">Skills need a newer Verde.</p>
      </Match>
      <Match when={skills()?.status === 'error'}>
        <p class="cursor-text select-text text-[12.5px] text-[var(--warning)]" role="alert">Could not load skills.</p>
      </Match>
      <Match when={skills()?.status === 'ok'}>
        <Show when={notice()}>
          {(message) => (
            <div role="status" class="mb-2 flex items-center gap-2 rounded-[8px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2.5 py-2 text-[12px] text-[var(--text-muted)]">
              <span class="min-w-0 flex-1 cursor-text select-text">{message()}</span>
              <button
                type="button"
                aria-label="Dismiss notice"
                class={`shrink-0 cursor-pointer rounded px-1 text-[11.5px] text-[var(--text-subtle)] hover:text-[var(--text)] ${FOCUS}`}
                onClick={() => setNotice(null)}
              >
                Dismiss
              </button>
            </div>
          )}
        </Show>

        <Show
          when={selectedName()}
          fallback={
            <Show
              when={list().length > 0}
              fallback={
                <p class="cursor-text select-text text-[12.5px] text-[var(--text-muted)]">
                  {props.companion.name} has no skills yet. Ask {props.companion.name} to turn something it does well into a skill.
                </p>
              }
            >
              <ul class="flex flex-col gap-1.5" aria-label="Skills">
                <For each={list()}>
                  {(skill) => {
                    const problemNote = () => skillProblemLabel(skill.problem)
                    return (
                      <li>
                        <button
                          type="button"
                          class={`flex w-full cursor-pointer flex-col gap-0.5 rounded-[10px] border border-[var(--border-muted)] bg-[var(--chat-black)] p-2.5 text-left text-[12.5px] hover:bg-[var(--accent-hover)] ${FOCUS}`}
                          aria-label={`Open skill ${skill.name}`}
                          onClick={() => void openSkill(skill.name)}
                        >
                          <span class="font-medium text-[var(--text)]">{skill.name}</span>
                          <Show when={skill.description}>
                            <span class="line-clamp-2 text-[12px] text-[var(--text-muted)]">{skill.description}</span>
                          </Show>
                          <Show when={problemNote()}>
                            {(note) => <span class="text-[11.5px] text-[var(--warning)]">{note()}</span>}
                          </Show>
                        </button>
                      </li>
                    )
                  }}
                </For>
              </ul>
            </Show>
          }
        >
          {(name) => (
            <div class="flex flex-col gap-2">
              <div class="flex items-center gap-2">
                <button
                  type="button"
                  class={BUTTON}
                  aria-label="Back to skills list"
                  onClick={backToList}
                >
                  ← Skills
                </button>
                <h2 class="min-w-0 flex-1 truncate text-[13px] font-semibold text-[var(--text)]">{name()}</h2>
              </div>

              <Show when={loadingSkill()}>
                <p class="text-[12.5px] text-[var(--text-muted)]" role="status">Loading skill…</p>
              </Show>

              <Show when={!loadingSkill() && readError()}>
                {(message) => (
                  <div class="flex flex-col gap-2">
                    <p class="cursor-text select-text text-[12.5px] text-[var(--warning)]" role="alert">{message()}</p>
                    <div class="flex gap-1.5">
                      <button type="button" class={DANGER} onClick={() => setConfirmRemove(true)}>Remove</button>
                    </div>
                  </div>
                )}
              </Show>

              <Show when={!loadingSkill() && opened()}>
                {(current) => (
                  <Show
                    when={editing()}
                    fallback={
                      <>
                        <pre class="max-h-[50vh] min-h-[6rem] cursor-text overflow-auto whitespace-pre-wrap rounded-[8px] bg-[var(--chat-black)] p-2.5 font-[inherit] text-[12.5px] select-text">
                          {current().content || 'Empty.'}
                        </pre>
                        <div class="flex gap-1.5">
                          <button type="button" class={BUTTON} onClick={startEdit}>Edit</button>
                          <button type="button" class={DANGER} onClick={() => { setRemoveError(null); setConfirmRemove(true) }}>Remove</button>
                        </div>
                      </>
                    }
                  >
                    <textarea
                      class={`min-h-[12rem] w-full cursor-text resize-y rounded-[8px] border border-[var(--border-muted)] bg-[var(--chat-black)] p-2.5 text-[12.5px] outline-none focus:border-[var(--accent)] ${FOCUS}`}
                      aria-label={`Edit ${current().name}`}
                      value={draft()}
                      onInput={(event) => {
                        setDraft(event.currentTarget.value)
                        if (saveError() && !conflict()) setSaveError(null)
                      }}
                    />
                    <Show when={tooBig()}>
                      <p class="cursor-text select-text text-[11.5px] text-[var(--warning)]" role="alert">Too long: skills are capped at 64 KB.</p>
                    </Show>
                    <Show when={saveError()}>
                      {(message) => (
                        <div role="alert" class="flex flex-wrap items-center gap-2 text-[11.5px] text-[var(--warning)]">
                          <span class="cursor-text select-text">{message()}</span>
                          <Show when={conflict()}>
                            <button type="button" class={BUTTON} disabled={reloading() || saving()} onClick={() => void reloadSkill()}>
                              {reloading() ? 'Reloading…' : 'Reload'}
                            </button>
                          </Show>
                        </div>
                      )}
                    </Show>
                    <div class="flex gap-1.5">
                      <button type="button" class={PRIMARY} disabled={saving() || tooBig()} onClick={() => void save()}>Save</button>
                      <button
                        type="button"
                        class={BUTTON}
                        disabled={saving()}
                        onClick={() => { setEditing(false); setConflict(false); setSaveError(null) }}
                      >
                        Cancel
                      </button>
                    </div>
                  </Show>
                )}
              </Show>

              <Show when={confirmRemove()}>
                <section
                  role="alertdialog"
                  aria-label={`Remove ${name()}`}
                  class="rounded-[10px] border border-[color-mix(in_srgb,var(--danger)_55%,var(--border-muted))] bg-[var(--chat-black)] p-2.5 text-[12.5px]"
                >
                  <p class="cursor-text select-text">
                    Remove <b>{name()}</b>?{otherFilesWarning()}
                  </p>
                  <Show when={removeError()}>
                    {(message) => <p class="mt-1 cursor-text select-text text-[11.5px] text-[var(--warning)]" role="alert">{message()}</p>}
                  </Show>
                  <div class="mt-2 flex gap-1.5">
                    <button type="button" class={DANGER} disabled={removing()} onClick={() => void confirmDelete()}>Remove</button>
                    <button
                      type="button"
                      class={BUTTON}
                      disabled={removing()}
                      onClick={() => { setConfirmRemove(false); setRemoveError(null) }}
                    >
                      Keep
                    </button>
                  </div>
                </section>
              </Show>
            </div>
          )}
        </Show>
      </Match>
    </Switch>
  )
}
