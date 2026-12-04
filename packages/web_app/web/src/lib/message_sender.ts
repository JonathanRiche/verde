/// Who sent a transcript row (Revision R6) and steer unwrapping.
///
/// Rows a companion sent carry `sender: {kind:"companion", companion_id, name}`;
/// everything else is the human ("You"). Steers arrive fenced for the provider
/// (`<verde_parent_message from_thread="…">…</verde_parent_message>` plus a
/// "(Steering from …)" or delegation trailer); the UI only ever shows the
/// inner words.

export interface CompanionSender {
  kind: 'companion'
  companion_id: string
  name: string
}

export function parseSender(raw: unknown): CompanionSender | null {
  if (!raw || typeof raw !== 'object') return null
  const row = raw as Record<string, unknown>
  if (row.kind !== 'companion') return null
  const companion_id = typeof row.companion_id === 'string' ? row.companion_id : ''
  const name = typeof row.name === 'string' ? row.name : ''
  if (!companion_id && !name) return null
  return { kind: 'companion', companion_id, name }
}

const STEER_OPEN = '<verde_parent_message from_thread="'
const STEER_CLOSE = '\n</verde_parent_message>'

/// A fenced steer: its inner words (escaped closers restored) and the source
/// thread named by the wrapper. Null when the body is not a fenced steer.
export function parentSteer(body: string): { text: string; from_thread: string } | null {
  if (!body.startsWith(STEER_OPEN)) return null
  const headerEnd = body.indexOf('">\n', STEER_OPEN.length)
  if (headerEnd < 0) return null
  const from_thread = body.slice(STEER_OPEN.length, headerEnd)
  const start = headerEnd + 3
  const end = body.lastIndexOf(STEER_CLOSE)
  if (end < 0) return null
  const text = end < start ? '' : body.slice(start, end).replaceAll('<\\/verde_parent_message>', '</verde_parent_message>')
  return { text, from_thread }
}

/// The words inside a fenced steer, whatever the row's role; null otherwise.
export const parentSteerBody = (body: string): string | null => parentSteer(body)?.text ?? null

/// A steer row id (`turn:<t>:steer:<id>` stored, `<turn>-steer-<id>` live).
export const isSteerId = (message_id: string | undefined) => Boolean(message_id && /(^|[:-])steer[:-]/.test(message_id))

/// How a row is attributed. Fenced steers always come from an agent: the
/// sending companion (by `sender`, else the wrapper's `from_thread` when it is
/// a known companion thread), otherwise a generic "Agent". Only unfenced rows
/// are the human's ("You", "steered" for an unfenced steer).
export interface RowAttribution {
  who: 'you' | 'companion' | 'agent' | 'other'
  companion_id: string
  name: string
  steered: boolean
  body: string
}

export interface Roster {
  nameOf: (companion_id: string) => string | undefined
  byThread: (thread_id: string) => { id: string; name: string } | undefined
}

export function attributeRow(
  message: { message_id?: string; role: string; body: string; sender?: CompanionSender | null },
  roster: Roster,
): RowAttribution {
  const fenced = parentSteer(message.body)
  const body = fenced ? fenced.text : message.body
  const sender = message.sender
  if (sender?.kind === 'companion') {
    const name = (sender.companion_id && roster.nameOf(sender.companion_id)) || sender.name || 'Companion'
    return { who: 'companion', companion_id: sender.companion_id, name, steered: Boolean(fenced) || isSteerId(message.message_id), body }
  }
  if (fenced) {
    const owner = fenced.from_thread ? roster.byThread(fenced.from_thread) : undefined
    return owner
      ? { who: 'companion', companion_id: owner.id, name: owner.name, steered: true, body }
      : { who: 'agent', companion_id: '', name: 'Agent', steered: true, body }
  }
  if (message.role === 'user') {
    return { who: 'you', companion_id: '', name: 'You', steered: isSteerId(message.message_id), body }
  }
  return { who: 'other', companion_id: '', name: '', steered: false, body }
}
