/// Prompt-box key policy. The textarea should stay a normal multiline field
/// until an explicit send; only a physical-keyboard Enter submits.

export interface ComposerKeyEvent {
  key: string
  shiftKey: boolean
  defaultPrevented?: boolean
  isComposing?: boolean
  keyCode?: number
}

export function composerEnterShouldSubmit(
  event: ComposerKeyEvent,
  options: { compact: boolean; coarsePointer: boolean },
): boolean {
  if (event.defaultPrevented) return false
  if (event.key !== 'Enter') return false
  if (event.shiftKey) return false
  // IME / soft-keyboard composition (iOS autocorrect, CJK candidates).
  if (event.isComposing || event.keyCode === 229) return false
  // Phone and tablet Return keys insert a newline; the send button submits.
  if (options.compact || options.coarsePointer) return false
  return true
}

export interface ComposerModifierKeyEvent extends ComposerKeyEvent {
  ctrlKey: boolean
  metaKey: boolean
  altKey: boolean
  repeat?: boolean
}

/// Ctrl/Cmd+Enter asks a mid-task question while a turn keeps working.
export function composerAskShortcut(event: ComposerModifierKeyEvent): boolean {
  return event.key === 'Enter' && (event.metaKey || event.ctrlKey) && !event.shiftKey && !event.altKey &&
    !event.defaultPrevented && !event.isComposing && event.keyCode !== 229
}

/// Shortcut label shown in Ask tooltips and hints.
export const composerAskKeyLabel = (platform: string): string =>
  /Mac|iPhone|iPad/.test(platform) ? 'Cmd+Enter' : 'Ctrl+Enter'
