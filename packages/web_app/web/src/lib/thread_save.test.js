import { afterAll, beforeAll, beforeEach, describe, expect, test } from 'bun:test'
import { JSDOM } from 'jsdom'
import { createRoot } from 'solid-js'
import { resetRuntimeIdentityForTests } from './live.ts'

const RUNTIME = '1'.repeat(32)
const local = new Map()
let store
let dispose_store
let row
let revision
let saves = []
/// Runs before the daemon answers a save, as another device or a turn does.
let meanwhile
let unreadable
let absent

const image = (path) => ({ path, mime: 'image/png', byte_size: 1 })
const chat = (id) => ({
  local_thread_id: id, title: 'Chat', archived: false, committed: true, pinned: true, pinned_at_ms: 5,
  last_activity_at: 100, provider_thread_id: 'session', provider: 'claude', harness: 'local_cli',
  model_ref: 'opus', reasoning_effort: 'low', reasoning_variant: null, fast_mode: 'off', access_mode: 'supervised',
  tui_dock_id: 7, cwd: '/work/sub', profile_id: 'local', runtime_id: RUNTIME, repository_id: 'primary', repository_cwd: 'sub',
  draft: 'not sent yet', draft_image: image('/a.png'), draft_images: [image('/a.png'), image('/b.png')],
})
/// What `chat.thread.list` leaves out of the row.
const listed = ({ tui_dock_id, draft, draft_image, draft_images, ...item }) => item

/// Like the daemon: a save replaces the whole row, and what it lacks is cleared.
function rpc(method, params) {
  if (method === 'core.status') return { result: { runtime_id: RUNTIME, instance_id: RUNTIME, runtime_capabilities: ['rpc.target.v1'] } }
  if (method === 'daemon.client.register') return { result: { client_id: 'web' } }
  if (method === 'core.snapshot') return { result: { turns: [], snapshot: { workspaces: [{ workspace_id: 'ws', label: 'Work', path: '/work' }] } } }
  if (method === 'chat.thread.list') return { result: { threads: absent ? [] : [listed(row)], store_revision: revision } }
  if (method === 'chat.message.list') return { result: { messages: [] } }
  if (method === 'chat.shell.run') return { result: { exit_code: 0 } }
  if (method === 'chat.turn.start') return { result: { turn_id: params.turn_id, created: true } }
  if (method === 'chat.turn.tail') return new Promise(() => {})
  if (method === 'chat.thread.get') {
    if (unreadable) return unreadable
    if (absent) return { error: { code: 'resource_not_found', message: 'No such chat' } }
    expect(params).toEqual({ workspace_id: 'ws', local_thread_id: row.local_thread_id, message_limit: 0 })
    return { result: { thread: { ...row, message_offset: 0, messages: [], issues: [] }, store_revision: revision } }
  }
  if (method === 'chat.thread.upsert') {
    meanwhile?.()
    saves.push(params)
    const expected = params.mutation.expected_store_revision
    if (expected !== undefined && expected !== revision) return { error: { code: 'conflict', message: 'The chat changed' } }
    expect(params.thread.messages).toBeUndefined()
    const cleared = Object.fromEntries(Object.keys(row).map((key) => [key, null]))
    row = Object.fromEntries(Object.keys(row).map((key) => [key, params.thread[key] ?? cleared[key]]))
    absent = false
    revision++
    return { result: { applied: true, store_revision: revision } }
  }
  return { result: {} }
}

const outside = { window: globalThis.window, localStorage: globalThis.localStorage, fetch: globalThis.fetch }

beforeAll(async () => {
  globalThis.window = new JSDOM('', { url: 'https://verde.example/' }).window
  globalThis.localStorage = { getItem: (key) => local.get(key) ?? null, setItem: (key, value) => { local.set(key, value) }, removeItem: (key) => { local.delete(key) } }
  globalThis.fetch = async (url, init) => {
    if (String(url).startsWith('/api/chat-connections')) return Response.json({ connections: [], defaults: [] })
    const { method, params } = JSON.parse(init.body)
    return Response.json(await rpc(method, params))
  }
  const { createAppStore } = await import('./store.ts')
  // Its own store: other files wait for what the shared one lists first.
  createRoot((dispose) => { store = createAppStore(); dispose_store = dispose })
})

afterAll(() => {
  dispose_store()
  for (const [name, value] of Object.entries(outside)) {
    if (value === undefined) delete globalThis[name]
    else globalThis[name] = value
  }
  resetRuntimeIdentityForTests()
})

let count = 0
let pane
const list = async () => {
  // Any settings write re-reads the snapshot and the chats.
  store.updateCommitConfig({})
  while (store.threadsByWorkspace().ws?.[0]?.local_thread_id !== row.local_thread_id) await new Promise((done) => setTimeout(done, 1))
}
beforeEach(async () => {
  row = chat(`saved-${++count}`)
  revision = 40
  saves = []
  meanwhile = unreadable = undefined
  absent = false
  pane = { kind: 'chat', workspace_id: 'ws', pane_id: 5000 + count, thread_id: row.local_thread_id, title: 'Chat', provider: 'claude' }
  await list()
})
const rename = (value) => store.runSidebarContextAction({ action: 'thread-rename', workspace: { workspace_id: 'ws', label: 'Work', path: '/work' }, pane, value })

describe('a chat changed in the web page keeps the rest of its row', () => {
  const changes = {
    rename: [() => rename('New name'), { title: 'New name' }],
    model: [() => store.updateThreadSettings(pane, { model_ref: 'sonnet' }), { model_ref: 'sonnet' }],
    effort: [() => store.updateThreadSettings(pane, { reasoning_effort: 'high' }), { reasoning_effort: 'high' }],
    variant: [() => store.updateThreadSettings(pane, { reasoning_variant: 'max' }), { reasoning_variant: 'max' }],
    speed: [() => store.updateThreadSettings(pane, { fast_mode: 'on' }), { fast_mode: 'on' }],
    access: [() => store.updateThreadSettings(pane, { access_mode: 'full_access' }), { access_mode: 'full_access' }],
    provider: [() => { row.fast_mode = 'on'; return store.updateThreadSettings(pane, { provider: 'codex', model_ref: 'gpt-5' }) }, { provider: 'codex', model_ref: 'gpt-5', provider_thread_id: null, fast_mode: 'off' }],
    'shell command': [async () => { store.setDraftFor(pane, '!ls'); await store.sendDraft(pane) }, {}],
    message: [async () => { store.setDraftFor(pane, 'hello'); await store.sendDraft(pane) }, {}],
  }
  for (const [name, [change, changed]] of Object.entries(changes)) test(name, async () => {
    const before = { ...row }
    await change()
    expect(saves).toHaveLength(1)
    expect(row).toEqual({ ...before, ...changed })
  })

  test('connection, in a chat that has not started', async () => {
    Object.assign(row, { committed: false, provider_thread_id: null, runtime_id: null })
    const before = { ...row }
    absent = true
    store.updateCommitConfig({})
    while (store.threadsByWorkspace().ws?.length) await new Promise((done) => setTimeout(done, 1))
    absent = false
    await list()
    expect(await store.setChatConnection(pane, 'local')).toBe(true)
    expect(row).toEqual({ ...before, profile_id: 'local', repository_cwd: null })
  })
})

test('two quick changes both arrive', async () => {
  const before = { ...row }
  await Promise.all([
    store.updateThreadSettings(pane, { model_ref: 'sonnet' }),
    store.updateThreadSettings(pane, { reasoning_effort: 'high' }),
    rename('New name'),
  ])
  expect(row).toEqual({ ...before, model_ref: 'sonnet', reasoning_effort: 'high', title: 'New name' })
  expect(saves).toHaveLength(3)
})

test('a change made elsewhere between reading and saving is kept', async () => {
  const before = { ...row }
  meanwhile = () => { meanwhile = undefined; row.draft = 'typed on the computer'; revision++ }
  await rename('New name')
  expect(saves.map((save) => save.mutation.expected_store_revision)).toEqual([40, 41])
  expect(new Set(saves.map((save) => save.mutation.request_key)).size).toBe(2)
  expect(row).toEqual({ ...before, title: 'New name', draft: 'typed on the computer' })
})

test('a computer that never rests does not block the change', async () => {
  const before = { ...row }
  meanwhile = () => { revision++ }
  await rename('New name')
  expect(saves).toHaveLength(4)
  expect(saves.at(-1).mutation.expected_store_revision).toBeUndefined()
  expect(row).toEqual({ ...before, title: 'New name' })
})

describe('nothing is saved over a chat that cannot be read', () => {
  for (const [answer, notice] of [
    [{ error: { code: 'store_unavailable', message: 'The store is busy' } }, 'The store is busy'],
    [{ result: {} }, null],
  ]) test(JSON.stringify(answer), async () => {
    const before = { ...row }
    unreadable = answer
    await rename('New name')
    expect(store.notice()).toBe(notice ?? 'could not rename chat')
    await store.updateThreadSettings(pane, { model_ref: 'sonnet' })
    expect(store.notice()).toBe(notice ?? 'model change did not apply')
    expect(saves).toEqual([])
    expect(row).toEqual(before)
  })
})

test('a chat the computer has not stored yet is saved from the page', async () => {
  absent = true
  await store.updateThreadSettings(pane, { model_ref: 'sonnet' })
  expect(saves).toHaveLength(1)
  expect(saves[0].thread).toMatchObject({ local_thread_id: pane.thread_id, provider: 'claude', model_ref: 'sonnet' })
  expect(saves[0].mutation.expected_store_revision).toBeUndefined()
})
