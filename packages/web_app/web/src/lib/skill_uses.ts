/// "🧩 Using skill: X" chips. The daemon decides which tool rows opened a skill
/// and attaches `skill_uses`; nothing here reads tool text.

import type { FilePreview } from './file_preview'
import { unwrapResult } from './live'
import type { RpcEnvelope } from './types'

/// What a tap does: the companion's Skills tab, the read-only viewer, nothing.
export type SkillOpen = 'companion' | 'file' | 'none'

export interface SkillUse {
  name: string
  /// Host path for display only; "" when unknown. Never sent back.
  path: string
  companion_id: string
  open: SkillOpen
}

const text = (value: unknown): string => (typeof value === 'string' ? value : '')

/// One entry per usable row; malformed rows are dropped, so they show no chip.
export function parseSkillUses(raw: unknown): SkillUse[] {
  if (!Array.isArray(raw)) return []
  return raw.flatMap((value): SkillUse[] => {
    if (!value || typeof value !== 'object') return []
    const row = value as Record<string, unknown>
    const name = text(row.name)
    const companion_id = text(row.companion_id)
    const open = row.open
    if (!name.trim() || (open !== 'companion' && open !== 'file' && open !== 'none')) return []
    if (open === 'companion' && !companion_id) return []
    return [{ name, path: text(row.path), companion_id, open }]
  })
}

/// A live row's uses after another event for the same call. Later events may
/// omit the field, which never takes a chip away.
export function updatedSkillUses(raw: unknown, previous: SkillUse[] | undefined): SkillUse[] {
  const next = parseSkillUses(raw)
  return next.length > 0 ? next : previous ?? []
}

/// A SKILL.md's leading `---` block and the text after it; null without a
/// closed block. Markdown would read the closing `---` as a heading underline.
export function splitSkillHeader(source: string): { header: string; body: string } | null {
  const match = /^---[ \t]*\r?\n([\s\S]*?)(?:(?<=\n)---[ \t]*(?:\r?\n|$))/.exec(source)
  if (!match) return null
  return { header: match[1]!.replace(/\r\n/g, '\n').trimEnd(), body: source.slice(match[0].length) }
}

export interface SkillUseTarget {
  workspace_id: string
  local_thread_id: string
  tool_call_id: string
  name: string
}

export const SKILL_UNREACHABLE = "Can't reach the host. Check the connection and try again."

export function skillReadProblem(code: string): string {
  switch (code) {
    case 'not_found': return 'This skill is no longer there.'
    case 'skill_too_large': return 'Too large to open: skills are capped at 64 KB.'
    case 'skill_unreadable': return "This skill can't be read."
    case 'forbidden':
    case 'insufficient_scope': return "You don't have access to this skill."
    case 'unknown_method':
    case 'method_not_found': return 'Skills need a newer Verde.'
    case 'unavailable':
    case 'daemon_unavailable': return SKILL_UNREACHABLE
    default: return 'Could not open this skill.'
  }
}

/// Reads a recorded use's SKILL.md for the file viewer. The request names the
/// recorded use, never a path.
export async function loadSkillPreview(
  call: (method: string, params: unknown) => Promise<RpcEnvelope>,
  target: SkillUseTarget,
): Promise<FilePreview> {
  let response: RpcEnvelope
  try {
    response = await call('chat.skill.read', target)
  } catch {
    return { kind: 'none', reason: SKILL_UNREACHABLE }
  }
  if (response.error || response.ok === false) {
    // The gateway's own failures carry a bare string instead of {code}.
    // A saved connection that failed has only its Zig error name as message.
    const error = response.error as unknown
    const fields = (error && typeof error === 'object' ? error : {}) as { code?: unknown; message?: unknown }
    const code = typeof error === 'string' ? error
      : text(fields.code) || (/^(Remote|Runtime)[A-Z]\w+$/.test(text(fields.message)) ? 'unavailable' : '')
    return { kind: 'none', reason: skillReadProblem(code) }
  }
  const content = unwrapResult<{ content?: unknown }>(response)?.content
  return typeof content === 'string'
    ? { kind: 'markdown', text: content }
    : { kind: 'none', reason: skillReadProblem('') }
}
