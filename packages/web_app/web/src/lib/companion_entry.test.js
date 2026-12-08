import { describe, expect, test } from 'bun:test'
import { COMPANIONS_WORKSPACE_ID, MAX_COMPANIONS, companionPaletteCommands, withoutCompanionsWorkspace } from './companion'
import { COMPANION_PREF_DEFAULTS, companionPrefs } from './companion_prefs'

describe('companion prefs without storage', () => {
  test('defaults match COMPANION_PREF_DEFAULTS and setters work without localStorage', () => {
    expect(companionPrefs.headerDetails()).toBe(COMPANION_PREF_DEFAULTS.companion_header_details)
    expect(companionPrefs.sidebarEntry()).toBe(COMPANION_PREF_DEFAULTS.companion_sidebar_entry)
    expect(companionPrefs.paletteCommands()).toBe(COMPANION_PREF_DEFAULTS.companion_palette_commands)
    expect(companionPrefs.matchThemeColors()).toBe(COMPANION_PREF_DEFAULTS.match_theme_colors)
    expect(companionPrefs.reduceMotion()).toBe(COMPANION_PREF_DEFAULTS.reduce_motion)

    companionPrefs.setPaletteCommands(false)
    expect(companionPrefs.paletteCommands()).toBe(false)
    companionPrefs.setPaletteCommands(true)
    companionPrefs.setSidebarEntry(false)
    expect(companionPrefs.sidebarEntry()).toBe(false)
    companionPrefs.setSidebarEntry(true)
  })
})

describe('entry point visibility', () => {
  const row = (workspace_id) => ({ workspace: { workspace_id, label: workspace_id }, closed: false })

  test('the Companions workspace never gets its own switcher row', () => {
    const rows = [row('verde'), row(COMPANIONS_WORKSPACE_ID), row('cloud')]
    expect(withoutCompanionsWorkspace(rows).map((r) => r.workspace.workspace_id)).toEqual(['verde', 'cloud'])
  })

  test('palette commands follow the pref and the companion limit', () => {
    expect(companionPaletteCommands(false, 0)).toEqual([])
    expect(companionPaletteCommands(true, 0).map((r) => [r.id, r.title, r.disabled]))
      .toEqual([['companion.new', 'New companion…', false], ['companion.open', 'Open companions', false]])
    expect(companionPaletteCommands(true, MAX_COMPANIONS)[0].disabled).toBe(true)
  })
})

describe('Companions workspace is not a workspace (R4)', () => {
  test('filtered from lists and never selectable', async () => {
    const { userWorkspaces, selectableWorkspaceId } = await import('./companion_ids')
    expect(userWorkspaces([{ workspace_id: 'verde' }, { workspace_id: COMPANIONS_WORKSPACE_ID }]).map((row) => row.workspace_id)).toEqual(['verde'])
    expect(selectableWorkspaceId(COMPANIONS_WORKSPACE_ID)).toBeNull()
    expect(selectableWorkspaceId('verde')).toBe('verde')
    expect(selectableWorkspaceId(null)).toBeNull()
  })
})
