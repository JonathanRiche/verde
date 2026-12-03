import { For, Show, createMemo } from 'solid-js'

import { COMPANIONS_WORKSPACE_ID } from '../lib/companion'
import { companionsHere, startedBy } from '../lib/companion_r2'
import { companion } from '../lib/companion_state'
import { store } from '../lib/store'
import type { LivePane } from '../lib/types'
import { CompanionAvatar } from './CompanionAvatar'

/// Companion touches inside normal workspaces (mockup section 5): the
/// "Companions here" strip, "started by <Name>" with "↩ Back to <Name>", and
/// the "Asked <Name>" chips after an @mention.

const workspaceLabel = (id: string) => store.workspaces().find((row) => row.workspace_id === id)?.label ?? id

/// Who started a chat, from the crew index.
export function useStartedBy(pane: () => LivePane | null | undefined) {
  return createMemo(() => {
    const current = pane()
    if (!current || current.kind !== 'chat' || current.workspace_id === COMPANIONS_WORKSPACE_ID) return null
    const row = startedBy(companion.crewIndex(), store.owningWorkspaceId(current), current.thread_id)
    const owner = row ? companion.companions().find((item) => item.id === row.companion_id) : null
    return owner ?? null
  })
}

/// "started by <Name>" plus "↩ Back to <Name>" for a crew chat. `compact`
/// renders the mobile row under the pane title.
export function StartedBy(props: { pane: LivePane; compact?: boolean }) {
  const owner = useStartedBy(() => props.pane)
  return (
    <Show when={owner()}>
      {(row) => (
        <span class={`companion-ui flex min-w-0 items-center gap-1.5 ${props.compact ? 'px-3 py-1.5 lg:hidden' : 'shrink-0'}`}>
          <span class="flex min-w-0 items-center gap-1 truncate rounded-full bg-[var(--panel-alt)] py-0.5 pr-2 pl-1 text-[11px] text-[var(--text-muted)]">
            <CompanionAvatar look={row().look} shape={row().shape} color={row().color} state="idle" class="h-3.5 w-3.5" decorations={false} />
            <span class="truncate">started by {row().name}</span>
          </span>
          <button
            type="button"
            class="shrink-0 rounded-full border border-[var(--border-muted)] px-2 py-0.5 text-[11px] text-[var(--text)] hover:bg-[var(--accent-hover)]"
            onClick={() => void companion.openMain('companion', row().id)}
          >
            ↩ Back to {row().name}
          </button>
        </span>
      )}
    </Show>
  )
}

/// The "Companions here" strip for the selected workspace: avatars with
/// "N chats" for companions with crew here, and who can't work here.
export function CompanionsHere(props: { workspace_id: string | null | undefined }) {
  const strip = createMemo(() => {
    const id = props.workspace_id
    if (!id || id === COMPANIONS_WORKSPACE_ID) return null
    const data = companionsHere(companion.companions(), companion.crewIndex(), id)
    return data.here.length > 0 || data.limited.length > 0 ? data : null
  })
  const limitedText = (ids: string[]) => ids.map(workspaceLabel).join(', ') || 'no workspaces'
  return (
    <Show when={strip()}>
      {(data) => (
        <div class="companion-ui flex shrink-0 items-center gap-3 overflow-x-auto border-b border-[var(--border-muted)] bg-[var(--panel)] px-3 py-1.5 text-[12px] scrollbar-thin" role="region" aria-label="Companions here">
          <b class="shrink-0 text-[var(--text)]">Companions here</b>
          <For each={data().here}>
            {(row) => (
              <button
                type="button"
                class="flex shrink-0 items-center gap-1.5 rounded-full px-1.5 py-0.5 text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]"
                title={`Open ${row.companion.name}`}
                onClick={() => void companion.openMain('companion', row.companion.id)}
              >
                <CompanionAvatar look={row.companion.look} shape={row.companion.shape} color={row.companion.color} state={row.live ? 'working' : 'idle'} class="h-5 w-5" decorations={false} />
                {row.companion.name} · {row.chats} {row.chats === 1 ? 'chat' : 'chats'}
              </button>
            )}
          </For>
          <span class="flex-1" />
          <For each={data().limited}>
            {(row) => (
              <span class="shrink-0 select-text text-[var(--text-subtle)]">
                {row.companion.name} can't work here (limited to {limitedText(row.workspace_ids)})
              </span>
            )}
          </For>
        </div>
      )}
    </Show>
  )
}

/// "Asked <Name>" chips for questions sent from this chat in this session.
export function AskedChips(props: { pane: LivePane }) {
  const names = () => companion.askedFrom(props.pane.workspace_id, props.pane.thread_id ?? '')
  return (
    <Show when={names().length > 0}>
      <div class="mx-auto mb-2 flex w-full max-w-[900px] flex-wrap gap-1.5">
        <For each={names()}>
          {(entry) => {
            const row = () => companion.companions().find((item) => item.id === entry.id)
            return (
              <button
                type="button"
                class="companion-ui flex items-center gap-1 rounded-full border border-[var(--border-muted)] py-0.5 pr-2 pl-1 text-[11.5px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)]"
                title={`Asked: ${entry.text}`}
                onClick={() => void companion.openMain('companion', entry.id)}
              >
                <Show when={row()}>
                  {(item) => <CompanionAvatar look={item().look} shape={item().shape} color={item().color} state="idle" class="h-3.5 w-3.5" decorations={false} />}
                </Show>
                Asked {row()?.name ?? 'companion'}
              </button>
            )
          }}
        </For>
      </div>
    </Show>
  )
}
