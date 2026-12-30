import { useChatFindReveal } from './ChatFindBar'
import { Show, createSignal } from 'solid-js'

import { routineLabel } from '../lib/message_sender'
import type { Message } from '../lib/types'
import { Icon } from './Icons'

/// A scheduled routine run (`sender.kind === "routine"`): a compact event row
/// "⏰ Routine · <name> · <time>" instead of a user bubble. The header is a
/// button (click, Enter, Space) that reveals the routine's prompt as
/// selectable text. `prompt` is the body with the scheduler envelope already
/// stripped (attributeRow); `name` is "" for a deleted schedule.
export function RoutineEventRow(props: { message: Message; name: string; prompt: string; steered?: boolean }) {
  const [userOpen, setOpen] = createSignal(false)
  const find = useChatFindReveal()
  const open = () => userOpen() || find?.active()?.id === props.message.message_id
  const ms = () => props.message.created_at_ms ?? 0
  const time = () => (ms() > 0 ? new Date(ms()).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' }) : '')
  const promptId = () => `routine-prompt-${props.message.message_id}`
  return (
    <div class="min-w-0 px-1 text-[12px] text-[var(--text-subtle)]" role="note">
      <button
        type="button"
        class="flex max-w-full min-w-0 cursor-pointer items-center gap-1.5 rounded-[6px] px-1.5 py-0.5 text-left outline-none select-none hover:bg-[var(--accent-hover)] focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent)]"
        aria-expanded={open()}
        aria-controls={promptId()}
        title={open() ? 'Hide the routine prompt' : 'Show the routine prompt'}
        onClick={() => setOpen((value) => !value)}
      >
        <Icon name={open() ? 'chevronDown' : 'chevron'} class="h-3.5 w-3.5 shrink-0" />
        <span aria-hidden="true">⏰</span>
        <span class="min-w-0 truncate text-[var(--text-muted)]">{routineLabel(props.name)}</span>
        <Show when={props.steered}>
          <span class="shrink-0 rounded-full bg-[color-mix(in_srgb,var(--accent)_16%,transparent)] px-1.5 text-[10px] text-[var(--accent)]">steered</span>
        </Show>
        <Show when={time()}>
          <span class="shrink-0" aria-hidden="true">·</span>
          <time class="shrink-0" dateTime={new Date(ms()).toISOString()}>{time()}</time>
        </Show>
      </button>
      <Show when={open()}>
        <div
          id={promptId()}
          class="mt-1 ml-[22px] cursor-text rounded-[8px] border border-[var(--border-muted)] bg-[var(--panel-alt)] px-2.5 py-1.5 text-[13px] leading-[19px] whitespace-pre-wrap break-words text-[var(--text)] select-text [overflow-wrap:anywhere]"
        >
          {props.prompt || 'No prompt.'}
        </div>
      </Show>
    </div>
  )
}
