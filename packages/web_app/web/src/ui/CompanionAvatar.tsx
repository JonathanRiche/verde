import { Show, createMemo, type JSX } from 'solid-js'

import { companionPrefs } from '../lib/companion_prefs'
import { colorVars, drawLook, type CompanionState } from '../lib/companionLooks'
import { store } from '../lib/store'

/// A companion avatar: one of the v2 looks (lib/companionLooks.ts) in one of
/// the six states, recolored per companion (`color`: auto / original / hex)
/// and animated per look by the `.companion-avatar` rules in styles.css.
/// Motion stops for the "Reduce companion motion" pref, the verde.json
/// reduce-everything switch, and the OS reduced-motion setting.
export function CompanionAvatar(props: {
  look: string
  shape?: string
  color?: string
  state?: CompanionState
  class?: string
  /// Accessible name; omitted when a neighboring label already names it.
  label?: string
  /// Status badge / thought dots for waiting, blocked, done and thinking.
  decorations?: boolean
  /// Force a still pose (pickers).
  still?: boolean
}): JSX.Element {
  const art = createMemo(() => drawLook(props.look, props.state ?? 'idle', props.shape))
  const vars = createMemo(() => colorVars(art().look, props.color, companionPrefs.matchThemeColors()))
  const still = () => props.still || companionPrefs.reduceMotion() || store.uiConfig().reduced_motion
  const decorated = () => props.decorations !== false
  return (
    <span
      class={`companion-avatar cmp-st-${art().state} ${still() ? 'cmp-still' : ''} ${props.class ?? 'h-10 w-10'}`}
      role={props.label ? 'img' : undefined}
      aria-label={props.label}
      aria-hidden={props.label ? undefined : 'true'}
      title={props.label}
      data-look={art().look}
      data-state={art().state}
    >
      <svg
        class={`lk lk-${art().look}`}
        viewBox={art().viewBox}
        style={vars()}
        aria-hidden="true"
        innerHTML={art().svg}
      />
      <Show when={decorated()}>
        <Show when={art().state === 'blocked'}><span class="cmp-badge" style={{ background: 'var(--danger)' }}>!</span></Show>
        <Show when={art().state === 'done'}><span class="cmp-badge" style={{ background: 'var(--accent)' }}>✓</span></Show>
        <Show when={art().state === 'waiting'}><span class="cmp-badge" style={{ background: 'var(--warning)' }}>•</span></Show>
        <Show when={art().state === 'thinking'}><span class="cmp-thought"><i /><i /><i /></span></Show>
      </Show>
    </span>
  )
}
