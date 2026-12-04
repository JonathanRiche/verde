import { For, Show, createSignal, onCleanup, type JSX } from 'solid-js'

import { companion } from '../lib/companion_state'
import { REACTION_EMOJI, reactToMessage, reactorsLabel, toggleMine, type Reaction } from '../lib/reactions'
import { store } from '../lib/store'
import type { LivePane, Message } from '../lib/types'
import { CompanionAvatar } from './CompanionAvatar'

/// Message reactions (Revision R8): chips under a message (emoji, count,
/// companion reactor avatars), a picker on hover / right-click / the ☺ button,
/// and clicking your own chip removes it. Updates are optimistic and
/// idempotent; the daemon's `reaction` tail event and thread reload settle them.

/// Rows that can carry reactions: stored messages only (live tail rows have no
/// durable id yet).
export const reactable = (message: Message) =>
  !message.message_id.endsWith('-stream') && !/-tool-|-steer-/.test(message.message_id)

export function useReactions(props: { message: Message; pane: LivePane }) {
  const [picker, setPicker] = createSignal(false)
  const list = () => store.reactionsFor(props.message)
  const toggle = async (emoji: string, on: boolean) => {
    const thread_id = props.pane.thread_id
    if (!thread_id) return
    const before = list()
    store.setReactionOverride(props.message.message_id, toggleMine(before, emoji, on))
    try {
      await reactToMessage(store.workspaceCall, {
        workspace_id: store.owningWorkspaceId(props.pane), thread_id, message_id: props.message.message_id,
      }, emoji, on)
    } catch (error) {
      store.setReactionOverride(props.message.message_id, before)
      store.setNotice(error instanceof Error ? error.message : 'Could not react')
    }
  }
  return { picker, setPicker, list, toggle }
}

/// Wraps a message: right-click opens the picker; the ☺ button appears on
/// hover or keyboard focus; chips render underneath.
export function Reactable(props: { message: Message; pane: LivePane; align?: 'start' | 'center'; children: JSX.Element }) {
  const state = useReactions(props)
  const enabled = () => reactable(props.message) && Boolean(props.pane.thread_id)
  return (
    <div
      class="group/react relative min-w-0"
      onContextMenu={(event) => {
        if (!enabled() || window.getSelection()?.toString()) return
        event.preventDefault()
        state.setPicker(true)
      }}
    >
      {props.children}
      <Show when={enabled()}>
        <div class={`mt-1 flex flex-wrap items-center gap-1 ${props.align === 'center' ? 'mx-auto w-full max-w-full lg:max-w-[36rem]' : ''}`}>
          <ReactionChips list={state.list()} onToggle={(emoji, on) => void state.toggle(emoji, on)} />
          <div class="relative">
            <button
              type="button"
              class={`grid h-6 w-7 place-items-center rounded-full border border-[var(--border-muted)] text-[12px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] focus-visible:opacity-100 focus-visible:outline-2 focus-visible:outline-[var(--accent)] ${
                state.picker() ? 'opacity-100' : 'opacity-0 group-hover/react:opacity-100 group-focus-within/react:opacity-100'
              } [@media(pointer:coarse)]:opacity-60`}
              aria-label="Add reaction"
              aria-haspopup="menu"
              aria-expanded={state.picker()}
              onClick={() => state.setPicker((open) => !open)}
            >
              ☺+
            </button>
            <Show when={state.picker()}>
              <ReactionPicker
                mine={state.list().filter((row) => row.mine).map((row) => row.emoji)}
                onPick={(emoji, on) => { state.setPicker(false); void state.toggle(emoji, on) }}
                onClose={() => state.setPicker(false)}
              />
            </Show>
          </div>
        </div>
      </Show>
    </div>
  )
}

export function ReactionChips(props: { list: Reaction[]; onToggle: (emoji: string, on: boolean) => void }) {
  const nameOf = (id: string) => companion.companions().find((row) => row.id === id)?.name
  return (
    <For each={props.list}>
      {(reaction) => {
        const companions = () => reaction.reactors.filter((row) => row.kind === 'companion')
        return (
          <button
            type="button"
            class={`flex h-6 items-center gap-1 rounded-full border px-1.5 text-[12px] focus-visible:outline-2 focus-visible:outline-[var(--accent)] ${
              reaction.mine
                ? 'border-[var(--accent)] bg-[var(--accent-wash)] text-[var(--text)]'
                : 'border-[var(--border-muted)] text-[var(--text-muted)] hover:bg-[var(--accent-hover)]'
            }`}
            aria-pressed={reaction.mine}
            aria-label={`${reactorsLabel(reaction, nameOf)}${reaction.mine ? '. Remove your reaction' : '. Add yours'}`}
            title={reactorsLabel(reaction, nameOf)}
            onClick={() => props.onToggle(reaction.emoji, !reaction.mine)}
          >
            <span aria-hidden="true">{reaction.emoji}</span>
            <For each={companions().slice(0, 3)}>
              {(reactor) => {
                const row = () => companion.companions().find((item) => item.id === reactor.companion_id)
                return (
                  <Show when={row()} fallback={<span class="text-[10.5px]">{reactor.name ?? ''}</span>}>
                    {(item) => <CompanionAvatar look={item().look} shape={item().shape} color={item().color} state="idle" class="h-3.5 w-3.5" decorations={false} />}
                  </Show>
                )
              }}
            </For>
            <Show when={reaction.count > 1}><span class="tabular-nums">{reaction.count}</span></Show>
          </button>
        )
      }}
    </For>
  )
}

function ReactionPicker(props: { mine: string[]; onPick: (emoji: string, on: boolean) => void; onClose: () => void }) {
  let panel: HTMLDivElement | undefined
  const onPointer = (event: PointerEvent) => { if (panel && !panel.contains(event.target as Node)) props.onClose() }
  window.addEventListener('pointerdown', onPointer, true)
  onCleanup(() => window.removeEventListener('pointerdown', onPointer, true))
  queueMicrotask(() => panel?.querySelector<HTMLElement>('button')?.focus())
  return (
    <div
      ref={(node) => { panel = node }}
      role="menu"
      aria-label="Reactions"
      class="companion-ui anim-pop absolute bottom-full left-0 z-30 mb-1 flex gap-0.5 rounded-full border border-[var(--border-muted)] bg-[var(--panel)] p-1 shadow-[0_8px_28px_rgba(0,0,0,0.4)]"
      onKeyDown={(event) => {
        if (event.key === 'Escape') {
          event.preventDefault()
          event.stopPropagation()
          props.onClose()
          return
        }
        if (event.key !== 'ArrowRight' && event.key !== 'ArrowLeft') return
        const items = [...(panel?.querySelectorAll<HTMLElement>('button') ?? [])]
        const index = items.indexOf(document.activeElement as HTMLElement)
        event.preventDefault()
        items[(index + (event.key === 'ArrowRight' ? 1 : -1) + items.length) % items.length]?.focus()
      }}
    >
      <For each={[...REACTION_EMOJI]}>
        {(emoji) => {
          const on = () => props.mine.includes(emoji)
          return (
            <button
              type="button"
              role="menuitemcheckbox"
              aria-checked={on()}
              aria-label={`React ${emoji}`}
              class={`grid h-8 w-8 place-items-center rounded-full text-[17px] hover:bg-[var(--accent-hover)] ${on() ? 'bg-[var(--accent-wash)]' : ''}`}
              onClick={() => props.onPick(emoji, !on())}
            >
              {emoji}
            </button>
          )
        }}
      </For>
    </div>
  )
}
