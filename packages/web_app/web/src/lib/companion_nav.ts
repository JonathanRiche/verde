/// Opens the Companion panel from anywhere (palette, sidebar) without those
/// modules importing the panel. ui/Companion.tsx registers the opener and
/// publishes the companion count.

import { createSignal } from 'solid-js'

export type CompanionPanelTarget = 'chat' | 'create'

let opener: ((target: CompanionPanelTarget) => void) | null = null

export function registerCompanionOpener(open: (target: CompanionPanelTarget) => void): () => void {
  opener = open
  return () => { if (opener === open) opener = null }
}

export function openCompanionPanel(target: CompanionPanelTarget = 'chat'): boolean {
  if (!opener) return false
  opener(target)
  return true
}

const [companionCount, setCompanionCount] = createSignal(0)
export { companionCount, setCompanionCount }
