import { For, Show } from 'solid-js'

import { companion } from '../lib/companion_state'
import { loadSkillPreview, type SkillUse } from '../lib/skill_uses'
import { store } from '../lib/store'
import type { LivePane, Message } from '../lib/types'
import { CHIP, CHIP_BUTTON } from './CompanionChangeDetail'
import { openSkillViewer } from './FileViewer'

/// "🧩 Using skill: X" under the tool row (or collapsed group) that opened the
/// skill: one chip per recorded use.
export function SkillUseChips(props: { messages: Message[]; pane: LivePane }) {
  const chips = () => props.messages.flatMap((message) => (message.skill_uses ?? []).map((use) => ({ message, use })))
  return (
    <Show when={chips().length > 0}>
      <div class="companion-ui flex max-w-full flex-wrap gap-x-1.5">
        <For each={chips()}>{(chip) => <SkillUseChip use={chip.use} message={chip.message} pane={props.pane} />}</For>
      </div>
    </Show>
  )
}

function SkillUseChip(props: { use: SkillUse; message: Message; pane: LivePane }) {
  const label = () => `Using skill: ${props.use.name}`
  const content = () => <span class="min-w-0 truncate"><span aria-hidden="true">🧩 </span>{label()}</span>
  // The read names the recorded tool call; without one there is nothing to open.
  const opens = () => props.use.open === 'companion' || (props.use.open === 'file' && Boolean(props.message.tool_call_id))

  const openFile = () => {
    const { use, pane } = props
    const target = {
      workspace_id: store.owningWorkspaceId(pane),
      local_thread_id: pane.thread_id ?? '',
      tool_call_id: props.message.tool_call_id ?? '',
      name: use.name,
    }
    openSkillViewer(use.name, use.path, () => loadSkillPreview((method, params) => store.paneRpc(pane, method, params), target))
  }
  const open = async () => {
    const { use } = props
    if (use.open === 'file') return openFile()
    if (!companion.snapshot()) await companion.refresh()
    // A companion on another host has no Skills tab here; its file still opens.
    if (companion.companions().some((row) => row.id === use.companion_id)) await companion.openSkill(use.companion_id, use.name)
    else if (props.message.tool_call_id) openFile()
    else store.setNotice('This companion is no longer available.')
  }

  return (
    <Show when={opens()} fallback={<div class={CHIP} title={label()}>{content()}</div>}>
      <button type="button" class={CHIP_BUTTON} title={label()} aria-label={`Open skill ${props.use.name}`} onClick={() => void open()}>
        {content()}
      </button>
    </Show>
  )
}
