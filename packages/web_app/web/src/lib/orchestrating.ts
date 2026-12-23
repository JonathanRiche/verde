import type { OrchestratingChat } from './types'

/// Key of a chat in `workingChildrenByChat`.
export function orchestratingKey(workspace_id: string, thread_id: string): string {
  return `${workspace_id}\u0000${thread_id}`
}

/// Working linked chats per chat from a `core.snapshot`. The host decides what
/// counts (children on other machines included, companions left out); hosts
/// that predate the list send none, so no chat shows as orchestrating.
export function workingChildrenByChat(chats: readonly OrchestratingChat[] | null | undefined): Record<string, number> {
  const out: Record<string, number> = {}
  for (const chat of Array.isArray(chats) ? chats : []) {
    if (chat?.workspace_id && chat.local_thread_id && chat.working_children > 0) {
      out[orchestratingKey(chat.workspace_id, chat.local_thread_id)] = chat.working_children
    }
  }
  return out
}

/// Tooltip and accessible name of the row icon; null hides it.
export function orchestratingLabel(count: number): string | null {
  return count > 0 ? `Orchestrating: ${count} ${count === 1 ? 'chat' : 'chats'} working` : null
}
