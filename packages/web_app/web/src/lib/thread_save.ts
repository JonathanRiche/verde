import { unwrapResult } from './live'
import type { RpcEnvelope, Thread } from './types'

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

/// Saves that insist on the revision they read. Any write on the computer
/// moves it, so on a busy one the last try saves the row it just read anyway.
const GUARDED_SAVES = 3

/// GUI threads from `chat.open` are absent from the daemon store until the
/// first turn commits. A not-found get is that opening case, not a failed send.
function isAbsentDaemonThread(response: RpcEnvelope): boolean {
  const code = response.error?.code
  return code === 'resource_not_found' || code === 'not_found'
}

/// `chat.thread.upsert` overwrites metadata. Never copy transcript bodies into
/// that write: a 1 MiB command card makes `chat.thread.get` exceed the
/// transport limit, which is what blocked send on this Workspace 8 thread.
export function mergeThreadMetadata(existing: Thread, patch: Partial<Thread> = {}): Thread {
  const base = { ...existing }
  delete base.messages
  const rest = { ...patch }
  delete rest.messages
  return {
    ...base,
    committed: existing.committed ?? false,
    ...rest,
  }
}

export interface ThreadSave {
  workspace_id: string
  local_thread_id: string
  /// The page's own copy, saved only for a chat the daemon doesn't have yet.
  opening: () => Thread
  patch: (row: Thread) => Partial<Thread>
}

export interface ThreadSaved {
  response: RpcEnvelope
  /// The row as it was sent; null when the chat could not be read.
  thread: Thread | null
}

/// `chat.thread.upsert` replaces the whole row, and the page's catalog rows
/// lack the draft, its images and the terminal. So every save changes the row
/// the daemon has now, one save per chat at a time, and saves nothing when
/// that row cannot be read.
export function createThreadSaver(call: Call, mutation: () => Promise<{ client_id: string; request_key: string }>) {
  const queues = new Map<string, Promise<unknown>>()

  const run = async ({ workspace_id, local_thread_id, opening, patch }: ThreadSave): Promise<ThreadSaved> => {
    for (let attempt = 1; ; attempt++) {
      const read = await call('chat.thread.get', { workspace_id, local_thread_id, message_limit: 0 })
      const absent = isAbsentDaemonThread(read)
      if (!absent && (read.error || read.ok === false)) return { response: read, thread: null }
      const found = absent ? null : unwrapResult<{ thread?: Thread; store_revision?: number }>(read)
      const row = absent ? opening() : found?.thread
      if (row?.local_thread_id !== local_thread_id) return { response: { ok: false }, thread: null }
      const thread = mergeThreadMetadata(row, patch(row))
      const revision = attempt <= GUARDED_SAVES ? found?.store_revision : undefined
      const response = await call('chat.thread.upsert', {
        mutation: { ...await mutation(), ...(revision === undefined ? {} : { expected_store_revision: revision }) },
        workspace_id,
        thread,
      })
      if (response.error?.code !== 'conflict' || revision === undefined) return { response, thread }
    }
  }

  return (save: ThreadSave): Promise<ThreadSaved> => {
    const key = JSON.stringify([save.workspace_id, save.local_thread_id])
    const next = (queues.get(key) ?? Promise.resolve()).catch(() => {}).then(() => run(save))
    queues.set(key, next)
    const forget = () => { if (queues.get(key) === next) queues.delete(key) }
    next.then(forget, forget)
    return next
  }
}
