/// Labels of live tool rows; the daemon writes the same ones into saved chats.

/// The error text of a cancelled call that somebody refused; other cancelled calls were stopped.
export const TOOL_DENIED_TEXT = 'This was denied.'

const DENIED_LABELS: Record<string, string> = {
  read: 'Read denied', edit: 'Edit denied', delete: 'Delete denied', move: 'Move denied',
  search: 'Search denied', execute: 'Command denied', fetch: 'Fetch denied', mcp: 'MCP tool',
}

/// A command that may still wait for an answer hasn't run yet, so only a finished one says "Ran".
function commandLabel(status: string | null): string {
  switch (status) {
    case 'pending':
    case 'in_progress': return 'Command'
    case 'failed': return 'Command failed'
    case 'cancelled': return 'Command stopped'
    default: return 'Ran command'
  }
}

export function toolLabel(kind: string, status: string | null, title: string | null, error_text: string | null): string {
  if (kind === 'subagent') return 'Subagent'
  if (status === 'cancelled' && error_text === TOOL_DENIED_TEXT) return DENIED_LABELS[kind] ?? 'Tool denied'
  return title ?? (kind === 'execute' ? commandLabel(status) : kind)
}

export function toolDenied(status: string | null | undefined, author: string, body: string): boolean {
  return status === 'cancelled' && (author.endsWith(' denied') || body.endsWith(TOOL_DENIED_TEXT))
}
