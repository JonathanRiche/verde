/// Global companion appearance preferences (Companions v2, contract section 5).
///
/// `match_theme_colors` (default on): when off, companions whose color is
/// `auto` render with the Original palette. `reduce_motion` (default off):
/// still poses; the OS reduced-motion setting forces it too (in CSS).
/// `sidebar_entry` / `palette_commands` (default on): the "Companions" row
/// pinned at the top of the sidebar and the palette's companion commands.
/// The daemon's `config.ui.set` has no companion keys, so these live in this
/// browser's localStorage.

import { createRoot, createSignal } from 'solid-js'

const MATCH_KEY = 'verde.companions.match_theme_colors'
const MOTION_KEY = 'verde.companions.reduce_motion'
const SIDEBAR_KEY = 'verde.companions.companion_sidebar_entry'
const PALETTE_KEY = 'verde.companions.companion_palette_commands'
const HEADER_KEY = 'verde.companions.companion_header_details'

/// Defaults for every companion pref, in one place for tests and callers.
export const COMPANION_PREF_DEFAULTS = {
  match_theme_colors: true,
  reduce_motion: false,
  companion_sidebar_entry: true,
  companion_palette_commands: true,
  /// "Show workspace scope in companion header" (Revisions R3/R4).
  companion_header_details: false,
} as const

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
  const pref = (key: string, fallback: boolean) => {
    const [value, setValue] = createSignal(read(key, fallback))
    if (typeof window !== 'undefined') {
      // Another tab changed the pref: follow it.
      window.addEventListener('storage', (event) => { if (event.key === key) setValue(read(key, fallback)) })
    }
    return [value, (next: boolean) => { setValue(next); write(key, next) }] as const
  }
  const [matchThemeColors, setMatchThemeColors] = pref(MATCH_KEY, COMPANION_PREF_DEFAULTS.match_theme_colors)
  const [reduceMotion, setReduceMotion] = pref(MOTION_KEY, COMPANION_PREF_DEFAULTS.reduce_motion)
  const [sidebarEntry, setSidebarEntry] = pref(SIDEBAR_KEY, COMPANION_PREF_DEFAULTS.companion_sidebar_entry)
  const [paletteCommands, setPaletteCommands] = pref(PALETTE_KEY, COMPANION_PREF_DEFAULTS.companion_palette_commands)
  const [headerDetails, setHeaderDetails] = pref(HEADER_KEY, COMPANION_PREF_DEFAULTS.companion_header_details)
  return {
    matchThemeColors, setMatchThemeColors,
    reduceMotion, setReduceMotion,
    sidebarEntry, setSidebarEntry,
    paletteCommands, setPaletteCommands,
    headerDetails, setHeaderDetails,
  }
}

export const companionPrefs = createRoot(createPrefs)
