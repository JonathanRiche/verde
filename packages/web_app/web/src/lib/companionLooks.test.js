import { describe, expect, test } from 'bun:test'
import {
  COMPANION_LOOKS, COMPANION_STATES, CUBBY_SHAPES, KEY_VAR, ORIGINAL_VARS, colorVars, drawLook, effectiveColor, parseColor,
} from './companionLooks'

describe('color resolution', () => {
  test('auto follows the theme, or renders as original when theme matching is off', () => {
    expect(effectiveColor('auto', true)).toBe('auto')
    expect(effectiveColor('auto', false)).toBe('original')
    expect(colorVars('moss', 'auto', true)).toEqual({})
    expect(colorVars('moss', 'auto', false)).toEqual(ORIGINAL_VARS)
  })

  test('original and pinned colors ignore the global setting', () => {
    expect(colorVars('leo', 'original', true)).toEqual(ORIGINAL_VARS)
    expect(colorVars('leo', '#0A84FF', false)).toEqual({ '--warning': '#0a84ff' })
  })

  test('a hex pins the look key color', () => {
    expect(colorVars('cubby', '#ff3b3b', true)).toEqual({ '--accent': '#ff3b3b' })
    expect(colorVars('cap', '#ff3b3b', true)).toEqual({ '--danger': '#ff3b3b' })
    for (const look of ['bloom', 'bolt', 'pup', 'leo']) expect(KEY_VAR[look]).toBe('--warning')
    for (const look of ['cubby', 'sprout', 'moss', 'wren']) expect(KEY_VAR[look]).toBe('--accent')
  })

  test('invalid colors are auto', () => {
    for (const value of ['red', '#fff', '#12345g', null, 3, 'AUTO']) expect(parseColor(value)).toBe('auto')
    expect(parseColor('#ABCDEF')).toBe('#abcdef')
  })
})

describe('look and shape fallback', () => {
  test('unknown look, shape and state render the defaults', () => {
    const art = drawLook('vireo', 'sleeping', 'star')
    expect(art.look).toBe('cubby')
    expect(art.shape).toBe('cube')
    expect(art.state).toBe('idle')
    expect(art.svg).toBe(drawLook('cubby', 'idle').svg)
  })

  test('the shape only applies to Cubby', () => {
    expect(drawLook('moss', 'idle', 'heart').shape).toBe('cube')
    expect(drawLook('cubby', 'idle', 'heart').svg).not.toBe(drawLook('cubby', 'idle', 'cube').svg)
    expect(drawLook('cubby', 'idle', 'unknown').svg).toBe(drawLook('cubby', 'idle', 'cube').svg)
  })

  test('every look, shape and state draws valid markup without NaN', () => {
    const arts = [
      ...COMPANION_LOOKS.flatMap((look) => COMPANION_STATES.map((state) => drawLook(look, state))),
      ...CUBBY_SHAPES.flatMap((shape) => COMPANION_STATES.map((state) => drawLook('cubby', state, shape))),
    ]
    for (const art of arts) {
      expect(art.svg.length).toBeGreaterThan(200)
      expect(art.svg).not.toContain('NaN')
      expect(art.svg).not.toContain('undefined')
      expect(art.viewBox.split(' ')).toHaveLength(4)
    }
  })

  test('Cubby is first in the picker order', () => {
    expect(COMPANION_LOOKS).toEqual(['cubby', 'sprout', 'moss', 'wren', 'cap', 'bloom', 'bolt', 'leo', 'pup'])
  })

  test('blocked uses the paused pose and waiting the approval pose', () => {
    expect(drawLook('sprout', 'blocked').svg).not.toBe(drawLook('sprout', 'idle').svg)
    expect(drawLook('sprout', 'waiting').svg).toContain('cubbyWave')
    expect(drawLook('sprout', 'thinking').svg).toBe(drawLook('sprout', 'idle').svg)
  })
})

test('theme poles flip on light themes (mockups/themes.js)', async () => {
  const { companionPoles } = await import('./theme')
  expect(companionPoles({ bg: '#0d1213', text: '#f0f0f5', muted: '#38393e', border: '#375846', accent: '#50c878', dark: true }))
    .toEqual({ '--cmp-dark': '#0d1213', '--cmp-light': '#f0f0f5', '--cmp-muted': '#38393e', '--cmp-border': '#375846' })
  // Verde Light: text #0f1715, bg #edf1ef, accent #15803d.
  expect(companionPoles({ bg: '#edf1ef', text: '#0f1715', muted: '#dce2df', border: '#a6d4b8', accent: '#15803d', dark: false }))
    .toEqual({ '--cmp-dark': '#0b1110', '--cmp-light': '#ffffff', '--cmp-muted': '#898f8d', '--cmp-border': '#124c29' })
})
