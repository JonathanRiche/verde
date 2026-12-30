import { useChatFindReveal } from './ChatFindBar'
import { For, Show, createSignal } from 'solid-js'

import { exchangeAgentName, exchangeLabel, exchangeTime, type ExchangeGroup } from '../lib/crew_exchange'
import { companion } from '../lib/companion_state'
import { cardKey, cardOpen, setCardOpen } from '../lib/opened_cards'
import { paneTitle, type LivePane } from '../lib/types'
import { TranscriptRow } from './ChatPane'
import { Icon } from './Icons'
import { SkillUseChips } from './SkillUseChips'

/// One exchange between a companion and another chat as a quiet line,
/// "Juniper → Connections crew · 14:05". The line is a button that shows the
/// whole exchange as normal, selectable transcript rows. Whether it is open is
/// kept by turn id, so new messages and older pages do not change it.
export function CrewExchangeRow(props: { group: ExchangeGroup; pane: LivePane }) {
  const key = () => cardKey(props.pane, 'exchange', props.group.id)
  const [userOpen, setOpen] = createSignal(cardOpen(key()))
  const find = useChatFindReveal()
  const open = () => userOpen() || props.group.items.some(row => row.message_id === find?.active()?.id)
  const toggle = () => {
    setCardOpen(key(), !userOpen())
    setOpen((value) => !value)
  }
  const name = () => companion.companions().find((row) => row.thread_id === props.pane.thread_id)?.name || paneTitle(props.pane)
  const label = () => exchangeLabel(props.group, name())
  const ms = () => exchangeTime(props.group) ?? 0
  const time = () => (ms() > 0 ? new Date(ms()).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' }) : '')
  const bodyId = () => `exchange-${props.group.id}`
  return (
    <div class="min-w-0 text-[12px] text-[var(--text-subtle)]" data-exchange-messages={props.group.items.map((row) => row.message_id).join(' ')}>
      <button
        type="button"
        class="ml-1 flex max-w-full min-w-0 cursor-pointer items-center gap-1.5 rounded-[6px] px-1.5 py-0.5 text-left outline-none select-none hover:bg-[var(--accent-hover)] focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent)]"
        aria-expanded={open()}
        aria-controls={bodyId()}
        aria-label={[label(), props.group.live ? 'working' : '', time()].filter(Boolean).join(', ')}
        title={open() ? 'Hide this exchange' : 'Show this exchange'}
        onClick={toggle}
      >
        <Icon name={open() ? 'chevronDown' : 'chevron'} class="h-3.5 w-3.5 shrink-0" />
        <span class="min-w-0 truncate text-[var(--text-muted)]">{label()}</span>
        <Show when={props.group.live}>
          <span class="cmd-dot-pulse h-2 w-2 shrink-0 rounded-full bg-[var(--accent)]" aria-hidden="true" />
        </Show>
        <Show when={time()}>
          <span class="shrink-0" aria-hidden="true">·</span>
          <time class="shrink-0" dateTime={new Date(ms()).toISOString()}>{time()}</time>
        </Show>
      </button>
      <Show when={open()}>
        <div id={bodyId()} class="mt-2 flex flex-col gap-3 border-l border-[var(--border-muted)] pl-3">
          <For each={props.group.items.filter((row) => row.body || !row.message_id.endsWith('-stream'))}>
            {(message) => (
              <div class="min-w-0" data-transcript-item={`r:${message.message_id}`}>
                <TranscriptRow message={message} pane={props.pane} agentName={exchangeAgentName(props.group)} />
                <SkillUseChips messages={[message]} pane={props.pane} />
              </div>
            )}
          </For>
        </div>
      </Show>
    </div>
  )
}
