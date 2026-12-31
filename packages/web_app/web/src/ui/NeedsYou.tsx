import { Show } from 'solid-js'

import { companion } from '../lib/companion_state'
import { needs } from '../lib/needs_state'
import { countBadge, needsLabel } from '../lib/needs_you'
import { cardKey } from '../lib/questions'
import { Icon } from './Icons'

/// The way to the Needs-you inbox from anywhere, with or without companions.
/// `icon` sits in the compact top bar, `floating` beside the "Show sidebar"
/// button of the hidden-sidebar layout, `sidebar` in the sidebar's header.
/// It never disappears: at zero only the badge goes.
export function NeedsYouButton(props: { variant: 'icon' | 'floating' | 'sidebar' }) {
  const size = () => (props.variant === 'icon' ? 'grid h-10 w-10 rounded-[8px]'
    : props.variant === 'floating' ? 'absolute bottom-3 left-14 z-20 hidden h-8 w-8 rounded-[7px] border border-[var(--border-muted)] bg-[var(--panel)] shadow-[0_6px_20px_rgba(0,0,0,0.35)] lg:grid'
      : 'relative grid h-10 w-10 rounded-[7px] lg:h-7 lg:w-7')
  const toggle = () => { if (needs.isOpen()) companion.closeMain(); else needs.open() }
  return (
    <button
      type="button"
      data-needs-you-button
      class={`${props.variant === 'icon' ? 'relative' : ''} ${size()} shrink-0 cursor-pointer place-items-center hover:bg-[var(--accent-hover)] hover:text-[var(--text)] focus-visible:outline-2 focus-visible:outline-[var(--accent)] ${
        needs.isOpen() ? 'text-[var(--accent)]' : needs.total() > 0 ? 'text-[var(--warning)]' : 'text-[var(--text-subtle)]'
      }`}
      aria-label={needsLabel(needs.total())}
      aria-pressed={needs.isOpen()}
      title="Needs you"
      onClick={toggle}
    >
      <Icon name="inbox" class={props.variant === 'icon' ? 'h-5 w-5' : 'h-4 w-4'} />
      <Show when={needs.total() > 0}>
        <span class="pointer-events-none absolute -top-0.5 -right-0.5 grid h-4 min-w-4 place-items-center rounded-full bg-[var(--warning)] px-1 text-[10px] leading-none font-semibold text-black" aria-hidden="true">
          {countBadge(needs.total())}
        </span>
      </Show>
    </button>
  )
}

/// "Moss asks: Which map size?" when a new question arrives. It never takes
/// the focus and stays until the user acts on it; Dismiss only hides it.
export function NeedsYouCue() {
  const answer = () => {
    const cards = needs.cue()?.cards ?? []
    needs.open(cards.length === 1 ? cardKey(cards[0]!) : undefined)
  }
  return (
    // Always mounted, so a new text is announced. Below the notice toast.
    <div role="status" aria-live="polite" class="companion-ui pointer-events-none absolute inset-x-0 top-[calc(3.25rem+var(--safe-top))] z-40 flex justify-center px-3 lg:top-16 lg:justify-end lg:px-5">
      <Show when={needs.cue()}>
        {(cue) => (
          <div class="anim-reveal pointer-events-auto flex w-full max-w-[26rem] flex-wrap items-center gap-2 rounded-[10px] border border-[color-mix(in_srgb,var(--warning)_55%,var(--border-muted))] bg-[var(--panel)] px-3.5 py-2.5 text-[13px] text-[var(--text)] shadow-lg">
            <span class="min-w-0 flex-1 basis-[12rem] cursor-text break-words select-text">{cue().text}</span>
            <button type="button" class="min-h-[32px] cursor-pointer rounded-[7px] bg-[var(--accent)] px-3 text-[12.5px] font-medium text-black" onClick={answer}>Answer</button>
            <button type="button" class="min-h-[32px] cursor-pointer rounded-[7px] border border-[var(--border-muted)] px-2.5 text-[12.5px] hover:bg-[var(--accent-hover)]" onClick={() => needs.dismissCue()}>Dismiss</button>
          </div>
        )}
      </Show>
    </div>
  )
}
