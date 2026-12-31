import type { CrewExchange } from './crew_exchange'
import type { SystemEvent } from './delegation_event'
import type { MessageSender } from './message_sender'
import type { Reaction } from './reactions'
import type { SkillUse } from './skill_uses'
export type Source = 'daemon' | 'live' | 'mock'

export type Surface = 'chat' | 'terminals' | 'more'

export type PaneKind = 'chat' | 'terminal' | 'browser'

export interface Attachment {
  path: string
  mime: string
  byte_size?: number
  attachment_id?: string | null
  name?: string
}

export interface Message {
  message_id: string
  sort_index?: number
  role: string
  author: string
  body: string
  images?: Attachment[]
  /// Non-image files the user attached.
  files?: Attachment[]
  tool_call_id?: string | null
  tool_call_kind?: string | null
  tool_call_status?: string | null
  created_at_ms?: number | null
  /// Set when a companion sent this row (Revision R6) or a scheduled routine
  /// started it; absent means the human.
  sender?: MessageSender | null
  /// Set by the daemon on rows of a companion's exchange with another chat.
  crew_exchange?: CrewExchange | null
  /// Reaction chips (Revision R8).
  reactions?: Reaction[]
  /// Skills this tool row opened, decided by the daemon; absent means none.
  skill_uses?: SkillUse[]
  /// Set on rows Verde wrote itself; see `delegation_event.ts`.
  system_event?: SystemEvent | null
}

export type FollowupKind = 'queue' | 'steer'
export type FollowupState = 'pending' | 'sent_inline' | 'fallback_next_turn'

export interface PendingFollowup {
  kind: FollowupKind
  state: FollowupState
  text: string
  images: Attachment[]
  turn_id: string
  steer_id: string
  next_turn_id: string
  event_seq?: number
  delivery: 'unsent' | 'sending' | 'uncertain' | 'accepted'
}

export type ApprovalDecision = 'approve' | 'deny'

/// `pending_approval.request`: the request in its parts, see core-api.md.
export interface ApprovalRequest {
  kind: string
  /// What will run, change or be asked. Hidden characters are marked.
  text: string
  /// `text` is the real text; otherwise `store.approvalText` gets it.
  exact: boolean
  whole: boolean
  speaker: string
  says: string | null
  notes: string[]
  warnings: string[]
  card: { text: string; cut: boolean }
}

export interface PendingApproval {
  turn_id: string
  call_id: string
  title: string
  body: string
  /// Missing from an older daemon; then title and body say what it is.
  request?: ApprovalRequest
}

export interface Thread {
  profile_id?: string | null
  runtime_id?: string | null
  repository_id?: string | null
  repository_cwd?: string | null
  local_thread_id: string
  title: string
  /// Stable position in the workspace thread array; persisted workspace
  /// layout JSON references chat panes by this index.
  sort_index?: number
  archived?: boolean
  committed?: boolean
  /// Daemon-derived durable origin flag; absent on older daemons.
  human_initiated?: boolean
  /// Daemon-owned open/closed bit from chat.thread.list; chat.thread.close clears it.
  open?: boolean
  last_activity_at?: number | null
  model_ref?: string | null
  access_mode?: string | null
  provider?: string
  harness?: string
  draft?: string
  messages?: Message[]
  reasoning_effort?: string | null
  reasoning_variant?: string | null
  fast_mode?: string | null
  provider_thread_id?: string | null
  tui_dock_id?: number | null
  /// GitHub issues / pull requests linked with `chat.issue.link`
  /// (headless store_protocol `Thread.issues` / `ThreadListItem.issues`).
  issues?: IssueRef[]
}

/// Stable identity of a tracker item (headless issue_protocol.zig `IssueRef`).
export interface IssueRef {
  tracker?: string
  /// "github.com" or "<x>.ghe.com".
  host: string
  /// "owner/repo".
  repository: string
  /// "123".
  key: string
  number?: number | null
  /// "issue" | "pull_request".
  kind?: string
  url: string
  title?: string
}

export interface HerdrWorkspaceLink {
  remote_alias?: string | null
  session_name?: string | null
  workspace_id?: string | null
  attach_dock_id?: number | null
  attach_pane_id?: number | null
}

export interface Workspace {
  workspace_id: string
  label: string
  path: string
  archived?: boolean
  unread_count?: number
  /// Desktop-persisted open-pane layout (workspace_layout.zig v2 JSON).
  workspace_layout_json?: string | null
  selected_thread_index?: number
  provider?: string
  harness?: string
  draft?: string
  threads?: Thread[]
  messages?: Message[]
  pane_count?: number
  thread_count?: number
  herdr_link?: HerdrWorkspaceLink | null
  /// User-chosen identity slots (icon 0..15, color 0..7); null/absent = hash.
  icon_index?: number | null
  color_index?: number | null
}

export interface LivePane {
  profile_id?: string | null
  runtime_id?: string | null
  repository_id?: string | null
  repository_cwd?: string | null
  committed?: boolean
  pane_id: number
  workspace_id: string
  focused?: boolean
  maximized?: boolean
  kind: PaneKind
  thread_id?: string
  provider_thread_id?: string | null
  session_id?: string
  thread_index?: number
  thread_title?: string
  provider?: string
  model?: string | null
  reasoning_effort?: string | null
  reasoning_variant?: string | null
  fast_mode?: boolean | null
  access_mode?: string | null
  human_initiated?: boolean
  send_pending?: boolean
  completion_pending?: boolean
  completed_at_ms?: number | null
  pending_approval?: boolean
  attention?: boolean
  attention_reasons?: string[]
  dock_id?: number
  /// Native Palette pane id when the desktop Live projection is available.
  /// The web pane id remains stable across desktop restarts; commands which
  /// target the running desktop use this native id instead.
  native_pane_id?: number
  /// Native scrolling-tile identity. Panes sharing this id render as one
  /// scrolling item while retaining the desktop split tree inside it.
  scroll_group_id?: number
  running?: boolean
  /// Desktop-surface work status for terminals: the agent inside the pane is
  /// actively working. Distinct from `running`, which only means the shell
  /// process is alive.
  working?: boolean
  cwd?: string | null
  tab_count?: number
  active_tab_index?: number
}

export interface LiveActive {
  workspace_index?: number
  workspace_id?: string
  focused_pane_id?: number | null
  maximized_pane_id?: number | null
}

export type LayoutNode =
  | { leaf: number }
  | { split: { axis: 'horizontal' | 'vertical'; ratio: number; first: LayoutNode; second: LayoutNode } }

export function parseLayoutNode(raw: unknown): LayoutNode | null {
  if (!raw || typeof raw !== 'object') return null
  const rec = raw as Record<string, unknown>
  if (typeof rec.leaf === 'number') return { leaf: rec.leaf }
  const split = rec.split
  if (!split || typeof split !== 'object') return null
  const body = split as Record<string, unknown>
  const first = parseLayoutNode(body.first)
  const second = parseLayoutNode(body.second)
  if (!first || !second) return null
  return {
    split: {
      axis: body.axis === 'vertical' ? 'vertical' : 'horizontal',
      ratio: typeof body.ratio === 'number' ? Math.min(0.82, Math.max(0.18, body.ratio)) : 0.5,
      first,
      second,
    },
  }
}

export function layoutContains(node: LayoutNode, paneId: number): boolean {
  if ('leaf' in node) return node.leaf === paneId
  return layoutContains(node.split.first, paneId) || layoutContains(node.split.second, paneId)
}

export function layoutLeafCount(node: LayoutNode): number {
  if ('leaf' in node) return 1
  return layoutLeafCount(node.split.first) + layoutLeafCount(node.split.second)
}

export interface WorkspacePaneGroup {
  key: string
  panes: LivePane[]
  layout: LayoutNode
}

function filterGroupLayout(
  node: LayoutNode,
  native_ids: ReadonlySet<number>,
  web_id_by_native: ReadonlyMap<number, number>,
): LayoutNode | null {
  if ('leaf' in node) {
    if (!native_ids.has(node.leaf)) return null
    const web_id = web_id_by_native.get(node.leaf)
    return web_id == null ? null : { leaf: web_id }
  }
  const first = filterGroupLayout(node.split.first, native_ids, web_id_by_native)
  const second = filterGroupLayout(node.split.second, native_ids, web_id_by_native)
  if (!first) return second
  if (!second) return first
  return { split: { ...node.split, first, second } }
}

/// Projects the desktop's native split tree into stable web pane ids and
/// collects each scrolling tile as one top-level strip item.
export function workspacePaneGroups(panes: LivePane[], root: LayoutNode | null): WorkspacePaneGroup[] {
  const groups = new Map<string, LivePane[]>()
  for (const pane of panes) {
    const key = pane.scroll_group_id != null
      ? `native:${pane.scroll_group_id}`
      : pane.native_pane_id != null
        ? `native:${pane.native_pane_id}`
        : `web:${pane.pane_id}`
    const members = groups.get(key)
    if (members) members.push(pane)
    else groups.set(key, [pane])
  }

  const result: WorkspacePaneGroup[] = []
  for (const [key, members] of groups) {
    const web_id_by_native = new Map<number, number>()
    const native_ids = new Set<number>()
    for (const pane of members) {
      if (pane.native_pane_id == null) continue
      native_ids.add(pane.native_pane_id)
      web_id_by_native.set(pane.native_pane_id, pane.pane_id)
    }
    const layout = root ? filterGroupLayout(root, native_ids, web_id_by_native) : null
    if (layout) {
      result.push({ key, panes: members, layout })
      continue
    }
    for (const pane of members) {
      result.push({ key: `${key}:${pane.pane_id}`, panes: [pane], layout: { leaf: pane.pane_id } })
    }
  }
  return result
}

interface PaneRect {
  pane_id: number
  x: number
  y: number
  w: number
  h: number
}

function collectPaneRects(node: LayoutNode, rect: Omit<PaneRect, 'pane_id'>, rows: PaneRect[]): void {
  if ('leaf' in node) {
    rows.push({ pane_id: node.leaf, ...rect })
    return
  }
  const ratio = Math.min(0.78, Math.max(0.22, node.split.ratio))
  if (node.split.axis === 'vertical') {
    collectPaneRects(node.split.first, { ...rect, w: rect.w * ratio }, rows)
    collectPaneRects(node.split.second, {
      x: rect.x + rect.w * ratio,
      y: rect.y,
      w: rect.w * (1 - ratio),
      h: rect.h,
    }, rows)
  } else {
    collectPaneRects(node.split.first, { ...rect, h: rect.h * ratio }, rows)
    collectPaneRects(node.split.second, {
      x: rect.x,
      y: rect.y + rect.h * ratio,
      w: rect.w,
      h: rect.h * (1 - ratio),
    }, rows)
  }
}

export function adjacentPaneInGroups(
  groups: WorkspacePaneGroup[],
  current_id: number,
  direction: 'left' | 'right' | 'up' | 'down',
): number | null {
  const rects: PaneRect[] = []
  groups.forEach((group, index) => {
    collectPaneRects(group.layout, { x: index * 2, y: 0, w: 1, h: 1 }, rects)
  })
  const current = rects.find((rect) => rect.pane_id === current_id)
  if (!current) return null
  const cx = current.x + current.w / 2
  const cy = current.y + current.h / 2
  let best: { pane_id: number; score: number } | null = null
  for (const candidate of rects) {
    if (candidate.pane_id === current_id) continue
    const dx = candidate.x + candidate.w / 2 - cx
    const dy = candidate.y + candidate.h / 2 - cy
    const primary = direction === 'left' ? -dx : direction === 'right' ? dx : direction === 'up' ? -dy : dy
    if (primary <= 0) continue
    const secondary = direction === 'left' || direction === 'right' ? Math.abs(dy) : Math.abs(dx)
    // Prefer candidates aligned on the requested axis, then the nearest one
    // along it. This keeps up/down inside a stacked tile before considering a
    // pane in the next horizontal scrolling group.
    const score = secondary * 1000 + primary
    if (!best || score < best.score) best = { pane_id: candidate.pane_id, score }
  }
  return best?.pane_id ?? null
}

/// Desktop never paints every open pane. Collapse a large tree to the
/// focused leaf and its nearest sibling split (the on-screen neighborhood).
export function layoutNeighborhood(node: LayoutNode, focusedId: number | null): LayoutNode {
  if (layoutLeafCount(node) <= 2) return node
  if (focusedId == null || !layoutContains(node, focusedId) || 'leaf' in node) return node
  const inFirst = layoutContains(node.split.first, focusedId)
  const child = inFirst ? node.split.first : node.split.second
  const other = inFirst ? node.split.second : node.split.first
  if (layoutLeafCount(child) === 1) {
    return layoutLeafCount(other) === 1 ? node : child
  }
  if (layoutLeafCount(child) <= 2) return child
  return layoutNeighborhood(child, focusedId)
}

export function synthesizeSplit(first: number, second: number | null): LayoutNode {
  if (second == null || second === first) return { leaf: first }
  return {
    split: {
      axis: 'vertical',
      ratio: 0.58,
      first: { leaf: first },
      second: { leaf: second },
    },
  }
}

export interface SessionSummary {
  session_id: string
  workspace_id?: string
  label?: string
  command?: string
  running?: boolean
  status?: string
}

export interface TurnRecord {
  turn_id: string
  workspace_id: string
  local_thread_id: string
  status: string
  provider: string
  /// Daemon acceptance timestamp — the clock the desktop's working timer
  /// counts from. Absent on daemons predating the field.
  started_at_ms?: number
}

export interface FavoriteModel {
  provider: string
  model: string
}

export interface Snapshot {
  schema_version?: number
  store_revision?: number
  selected_workspace_index?: number
  workspaces?: Workspace[]
  surface_states?: Array<{ session_id: string; title?: string; status?: string }>
}

export interface OrchestratingChat {
  workspace_id: string
  local_thread_id: string
  working_children: number
}

export interface SnapshotResult {
  snapshot: Snapshot
  store_revision?: number
  change_cursor?: number | null
  sessions?: SessionSummary[]
  turns?: TurnRecord[]
  /// Chats whose linked children are working; absent from older hosts.
  orchestrating_chats?: OrchestratingChat[]
  config?: {
    ui?: {
      workspace_pane_gap?: number
      workspace_panes_per_view?: number
      workspace_scroll_direction?: string
      workspace_scroll_mode?: string
      workspace_scroll_threshold?: number
      unzoom_on_pane_navigation?: boolean
      reduced_motion?: boolean
      reduced_motion_parts?: Partial<Record<'pane_scroll' | 'pane_layout' | 'status_pulse' | 'chat' | 'chrome', boolean>>
    }
    chat?: {
      favorite_models?: FavoriteModel[]
    }
  }
}

export interface RpcError {
  code: string
  message: string
}

export interface RpcEnvelope {
  jsonrpc?: string
  id?: number | null
  ok?: boolean
  method?: string
  params?: unknown
  result?: unknown
  error?: RpcError
}

export interface HelloParams {
  source: Source
  status_envelope?: RpcEnvelope
}

export function workspaceThreads(workspace: Workspace | undefined): Thread[] {
  return workspace?.threads ?? []
}

export function threadMessages(thread: Thread | undefined): Message[] {
  return thread?.messages ?? []
}

export function isCommandRow(message: Message): boolean {
  return message.role === 'system' || Boolean(message.tool_call_kind)
}

export function isWorking(status: string | undefined): boolean {
  return status === 'working' || status === 'waiting'
}

export function paneIsActive(pane: LivePane): boolean {
  // `running` (shell alive) deliberately does not count: the desktop only
  // marks a terminal active while its surface reports work in progress.
  return Boolean(
    pane.send_pending ||
      pane.completion_pending ||
      pane.pending_approval ||
      pane.attention ||
      pane.working,
  )
}

export function paneTitle(pane: LivePane): string {
  if (pane.thread_title) return pane.thread_title
  if (pane.kind === 'chat') return 'Chat'
  if (pane.kind === 'terminal') return 'Terminal'
  return 'Browser'
}

export function isSubagentThreadId(local_thread_id: string | undefined | null): boolean {
  return typeof local_thread_id === 'string' && local_thread_id.startsWith('subagent:')
}

/// True when a human initiated this chat. Trusts the daemon's `human_initiated`
/// boolean when present; falls back on older daemons by excluding structurally
/// automated thread IDs and the companion workspace.
export function isHumanInitiatedThread(
  workspace_id: string | undefined | null,
  local_thread_id: string | undefined | null,
  explicit?: boolean | null,
): boolean {
  if (typeof explicit === 'boolean') return explicit
  if (workspace_id === 'verde-companions') return false
  if (typeof local_thread_id !== 'string' || local_thread_id.length === 0) return true
  return !(
    local_thread_id.startsWith('cli-thread-') ||
    local_thread_id.startsWith('remote-thread-') ||
    local_thread_id.startsWith('schedule-thread-') ||
    local_thread_id.startsWith('daemon-thread-') ||
    local_thread_id.startsWith('companion-thread-') ||
    local_thread_id.startsWith('subagent:')
  )
}

export function paneKey(workspaceId: string, paneId: number): string {
  return `${workspaceId}:${paneId}`
}
