/// Global companion appearance preferences (Companions v2, contract section 5).
///
/// `match_theme_colors` (default on): when off, companions whose color is
/// `auto` render with the Original palette. `reduce_motion` (default off):
/// still poses; the OS reduced-motion setting forces it too (in CSS).
/// The daemon's `config.ui.set` has no companion keys, so these live in this
/// browser's localStorage.

import { createRoot, createSignal } from 'solid-js'

const MATCH_KEY = 'verde.companions.match_theme_colors'
const MOTION_KEY = 'verde.companions.reduce_motion'

function read(key: string, fallback: boolean): boolean {
  try {
    const value = localStorage.getItem(key)
    return value === null ? fallback : value === 'true'
  } catch {
    return fallback
  }
}

function write(key: string, value: boolean): void {
  try { localStorage.setItem(key, String(value)) } catch { /* private mode: lasts for this page */ }
}

function createPrefs() {
  const [matchThemeColors, setMatch] = createSignal(read(MATCH_KEY, true))
  const [reduceMotion, setMotion] = createSignal(read(MOTION_KEY, false))
  if (typeof window !== 'undefined') {
    // Another tab changed a pref: follow it.
    window.addEventListener('storage', (event) => {
      if (event.key === MATCH_KEY) setMatch(read(MATCH_KEY, true))
      if (event.key === MOTION_KEY) setMotion(read(MOTION_KEY, false))
    })
  }
  return {
    matchThemeColors,
    reduceMotion,
    setMatchThemeColors: (value: boolean) => { setMatch(value); write(MATCH_KEY, value) },
    setReduceMotion: (value: boolean) => { setMotion(value); write(MOTION_KEY, value) },
  }
}

export const companionPrefs = createRoot(createPrefs)
