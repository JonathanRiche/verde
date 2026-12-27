import { describe, expect, test } from 'bun:test'

import { matchKeyAction } from './keybinds.ts'

const keyEvent = (overrides: Partial<KeyboardEvent>): KeyboardEvent => ({
  key: '',
  code: '',
  ctrlKey: false,
  metaKey: false,
  shiftKey: false,
  altKey: false,
  target: null,
  ...overrides,
} as KeyboardEvent)

describe('matchKeyAction', () => {
  test('matches Ctrl+Shift+0..9 active_select chords using physical digit keys', () => {
    expect(matchKeyAction(keyEvent({ key: '!', code: 'Digit1', ctrlKey: true, shiftKey: true })))
      .toEqual({ kind: 'active_select', index: 0 })
    expect(matchKeyAction(keyEvent({ key: '@', code: 'Digit2', ctrlKey: true, shiftKey: true })))
      .toEqual({ kind: 'active_select', index: 1 })
    expect(matchKeyAction(keyEvent({ key: ')', code: 'Digit0', ctrlKey: true, shiftKey: true })))
      .toEqual({ kind: 'active_select', index: 9 })
  })

  test('leaves characters typed with Option alone', () => {
    expect(matchKeyAction(keyEvent({ key: '#', code: 'Digit3', altKey: true }))).toBeNull()
  })

  test('still matches non-digit chords', () => {
    expect(matchKeyAction(keyEvent({ key: 'P', code: 'KeyP', ctrlKey: true, shiftKey: true }))).toBe('command_palette')
  })
})
