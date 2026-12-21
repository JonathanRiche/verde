import { describe, expect, test } from 'bun:test'
import { composerAskKeyLabel, composerAskShortcut, composerEnterShouldSubmit } from './composer_input'

const key = (overrides = {}) => ({
  key: 'Enter', shiftKey: false, ctrlKey: false, metaKey: false, altKey: false,
  defaultPrevented: false, isComposing: false, keyCode: 13, ...overrides,
})

describe('composerAskShortcut', () => {
  test('accepts Ctrl+Enter and Cmd+Enter', () => {
    expect(composerAskShortcut(key({ ctrlKey: true }))).toBe(true)
    expect(composerAskShortcut(key({ metaKey: true }))).toBe(true)
  })
  test('leaves plain Enter to the send policy', () => {
    expect(composerAskShortcut(key())).toBe(false)
    expect(composerEnterShouldSubmit(key(), { compact: false, coarsePointer: false })).toBe(true)
  })
  test('rejects other modifiers, handled events and IME composition', () => {
    expect(composerAskShortcut(key({ ctrlKey: true, shiftKey: true }))).toBe(false)
    expect(composerAskShortcut(key({ ctrlKey: true, altKey: true }))).toBe(false)
    expect(composerAskShortcut(key({ ctrlKey: true, defaultPrevented: true }))).toBe(false)
    expect(composerAskShortcut(key({ ctrlKey: true, isComposing: true }))).toBe(false)
    expect(composerAskShortcut(key({ ctrlKey: true, keyCode: 229 }))).toBe(false)
    expect(composerAskShortcut(key({ key: 'a', ctrlKey: true }))).toBe(false)
  })
  test('labels the shortcut per platform', () => {
    expect(composerAskKeyLabel('MacIntel')).toBe('Cmd+Enter')
    expect(composerAskKeyLabel('iPhone')).toBe('Cmd+Enter')
    expect(composerAskKeyLabel('Linux x86_64')).toBe('Ctrl+Enter')
  })
})
