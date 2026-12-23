import type { RpcEnvelope, Thread } from './types'

export interface ChatConnection {
  profile_id: string
  label: string
  phase: string
  ready: boolean
  runtime_id: string | null
  failure: string | null
}

export interface ConnectionCatalog {
  connections: ChatConnection[]
  defaults: { workspace_id: string; profile_id: string }[]
}

export function effectiveConnection(thread: Pick<Thread, 'profile_id' | 'committed' | 'provider_thread_id'>, workspace: string, catalog: ConnectionCatalog): string {
  if (thread.profile_id) return thread.profile_id
  // Existing local conversations must never move when a workspace default changes.
  if (thread.committed || thread.provider_thread_id) return 'local'
  return catalog.defaults.find((row) => row.workspace_id === workspace)?.profile_id ?? 'local'
}

/// The machine a crew or linked chat lives on when it is not this host. The
/// daemon sends it only on remote rows, so `null` means the chat is local.
export interface ChatHost {
  runtime_id: string
  /// Empty when the daemon only knows the machine's id.
  label: string
}

/// Reads `host: { runtime_id, label }` (`chat.links.list`) or `runtime_id` +
/// `host_label` (`companion.crew.list`, needs-you cards, activity).
export function parseChatHost(row: Record<string, unknown>): ChatHost | null {
  const nested = row.host && typeof row.host === 'object' ? row.host as Record<string, unknown> : null
  const runtime_id = nested ? nested.runtime_id : row.runtime_id
  const raw = nested ? nested.label : row.host_label
  const id = typeof runtime_id === 'string' ? runtime_id : ''
  const label = typeof raw === 'string' && raw !== id ? raw : ''
  return id || label ? { runtime_id: id, label } : null
}

/// The machine's name (the daemon's label, else the saved connection's), or
/// null when the chat is on this host.
export function remoteHostName(host: ChatHost | null | undefined, localRuntimeId: string | null, connections: readonly ChatConnection[] = []): string | null {
  if (!host || (host.runtime_id && host.runtime_id === localRuntimeId)) return null
  return host.label || connections.find((row) => host.runtime_id && row.runtime_id === host.runtime_id)?.label || 'another machine'
}

/// Why another machine's chat can't open here. This client only shows its own
/// host's chats, so paired, offline and unpaired machines read the same.
export function remoteChatNotice(name: string): string {
  return `This chat is on ${name}. Open Verde on ${name === 'another machine' ? 'that machine' : name} to see it.`
}

export async function fetchConnections(): Promise<ConnectionCatalog> {
  const response = await fetch('/api/chat-connections', { credentials: 'same-origin', cache: 'no-store' })
  // Paired sessions intentionally cannot inspect the owner's saved connections.
  if (response.status === 403) return { connections: [], defaults: [] }
  const data = await response.json()
  if (!response.ok || !Array.isArray(data.connections) || !Array.isArray(data.defaults)) {
    throw new Error(data.error?.message ?? 'Could not load saved connections')
  }
  return data
}

export async function connectionRpc(connection: ChatConnection, runtimeId: string | null | undefined, method: string, params: unknown): Promise<RpcEnvelope> {
  if (!connection.ready || !connection.runtime_id) throw new Error(`${connection.label}: ${connection.failure ?? connection.phase}. Check the connection before sending.`)
  if (runtimeId && runtimeId !== connection.runtime_id) throw new Error('This chat belongs to a different runtime. Restore its connection to continue.')
  const response = await fetch('/api/chat-connection-rpc', {
    method: 'POST', credentials: 'same-origin',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ profile_id: connection.profile_id, runtime_id: runtimeId ?? connection.runtime_id, method, params }),
  })
  return response.json()
}
