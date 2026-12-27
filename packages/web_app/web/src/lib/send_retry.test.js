import { afterAll, beforeAll, beforeEach, describe, expect, test } from 'bun:test'
import { JSDOM } from 'jsdom'
import { resetRuntimeIdentityForTests } from './live.ts'
import { createSendAttempts } from './send_attempts'

const RUNTIME = '1'.repeat(32)
const local = new Map()
let store
/// Turns the fake daemon accepted, in order. Like the real one, it answers a
/// repeated id with `created: false`, or "already consumed" once it finished.
let ran = []
let steers = []
let finished = new Set()
let starts = []
let running = []
let lose = 0
let refuse = null

function rpc(method, params) {
  if (method === 'core.status') return { result: { runtime_id: RUNTIME, instance_id: RUNTIME, runtime_capabilities: ['rpc.target.v1', 'chat.mid_task_reply.v1'] } }
  if (method === 'daemon.client.register') return { result: { client_id: 'web' } }
  if (method === 'core.snapshot') return { result: { turns: running, snapshot: { workspaces: [
    { workspace_id: 'ws', label: 'Work', path: '/work' }, { workspace_id: 'verde-companions', label: 'Companions', path: '/c' },
  ] } } }
  if (method === 'chat.thread.list') return { result: { threads: [{ local_thread_id: `chat-${params.workspace_id}`, title: 'Chat', committed: true, provider: 'claude' }] } }
  if (method === 'chat.message.list') return { result: { messages: [] } }
  if (method === 'chat.thread.get') return { error: { code: 'resource_not_found', message: 'chat thread not found' } }
  if (method === 'chat.turn.tail') return new Promise(() => {})
  if (method === 'chat.turn.steer' || method === 'chat.turn.mid_task_reply') {
    if (!steers.some((row) => row.steer_id === params.steer_id)) steers.push(params)
    return { result: { accepted: true } }
  }
  if (method === 'chat.turn.start') {
    starts.push(params)
    if (refuse) return { error: { code: 'access_denied', message: refuse } }
    if (finished.has(params.turn_id)) return { error: { code: 'invalid_state', message: 'turn id is already consumed; retry with a new turn id' } }
    const created = !ran.some((row) => row.turn_id === params.turn_id)
    if (created) ran.push(params)
    return { result: { turn_id: params.turn_id, created } }
  }
  return { result: {} }
}

const outside = { window: globalThis.window, localStorage: globalThis.localStorage, fetch: globalThis.fetch }
const until = async (ready) => { while (!ready()) await new Promise((done) => setTimeout(done, 1)) }

beforeAll(async () => {
  globalThis.window = new JSDOM('', { url: 'https://verde.example/' }).window
  globalThis.localStorage = { getItem: (key) => local.get(key) ?? null, setItem: (key, value) => { local.set(key, value) }, removeItem: (key) => { local.delete(key) } }
  globalThis.fetch = async (url, init) => {
    if (String(url).startsWith('/api/chat-connections')) return Response.json({ connections: [], defaults: [] })
    const { method, params } = JSON.parse(init.body)
    const answer = await rpc(method, params)
    if ((method === 'chat.turn.start' || method === 'chat.turn.mid_task_reply') && lose > 0) { lose--; throw new Error('connection lost') }
    return Response.json(answer)
  }
  store = (await import('./store.ts')).store
  // Any settings write re-reads the snapshot, which lists the workspaces.
  store.updateCommitConfig({})
  await until(() => store.threadsByWorkspace().ws?.length && store.threadsByWorkspace()['verde-companions']?.length)
})

afterAll(() => {
  for (const [name, value] of Object.entries(outside)) {
    if (value === undefined) delete globalThis[name]
    else globalThis[name] = value
  }
  resetRuntimeIdentityForTests()
})

let chat = 0
const paneIn = (workspace_id) => ({ kind: 'chat', workspace_id, pane_id: 1000 + chat, thread_id: `t-${chat}`, title: 'Chat', provider: 'claude' })
beforeEach(() => { chat++; ran = []; steers = []; finished = new Set(); starts = []; running = []; lose = 0; refuse = null })

const send = async (pane, text) => { store.setDraftFor(pane, text); await store.sendDraft(pane) }

describe('a message the daemon refuses', () => {
  test('stays in the chat box and in the companion panel, with the reason', async () => {
    const pane = paneIn('verde-companions')
    refuse = 'This companion is supervised'
    await send(pane, 'deploy it')
    expect(store.draftFor(pane)).toBe('deploy it')
    expect(store.messagesFor(pane)).toHaveLength(0)
    expect(store.notice()).toBe(refuse)
    // False keeps the panel's own text.
    expect(await store.sendPromptTo(pane, 'and this')).toBe(false)
    expect(store.draftFor(pane)).toBe('deploy it')
    refuse = null
    await store.sendDraft(pane)
    expect(ran.map((row) => row.prompt)).toEqual(['deploy it'])
    expect(store.draftFor(pane)).toBe('')
  })
})

describe('a message whose answer was lost', () => {
  for (const workspace_id of ['ws', 'verde-companions']) {
    test(`runs once when it is sent again (first message, ${workspace_id})`, async () => {
      const pane = paneIn(workspace_id)
      lose = 1
      await send(pane, 'deploy it')
      expect(store.draftFor(pane)).toBe('deploy it')
      await store.sendDraft(pane)
      expect(starts).toHaveLength(2)
      expect(ran.map((row) => row.prompt)).toEqual(['deploy it'])
      expect(store.draftFor(pane)).toBe('')
    })
  }

  test('is taken as delivered when it finished meanwhile', async () => {
    const pane = paneIn('ws')
    lose = 1
    await send(pane, 'deploy it')
    finished.add(ran[0].turn_id)
    await store.sendDraft(pane)
    expect(ran).toHaveLength(1)
    expect(store.draftFor(pane)).toBe('')
    expect(store.notice()).toBeNull()
    expect(store.paneWorking(pane)).toBe(false)
  })

  for (const how of ['sendDraft', 'submitFollowup']) {
    test(`is not delivered a second time into its own running turn (${how})`, async () => {
      const pane = paneIn('ws')
      lose = 1
      await send(pane, 'deploy it')
      running = [{ turn_id: ran[0].turn_id, workspace_id: 'ws', local_thread_id: pane.thread_id, status: 'working' }]
      store.updateCommitConfig({})
      await until(() => store.canAskWhileRunning(pane))
      await store[how](pane)
      expect(ran).toHaveLength(1)
      expect(steers).toEqual([])
      expect(store.pendingFollowup(pane)).toBeNull()
      expect(store.draftFor(pane)).toBe('')
      // Asked twice for want of an answer, a question about it arrives once too.
      lose = 1
      expect(await store.askWhileRunning(pane, 'How far?')).toBe(false)
      expect(await store.askWhileRunning(pane, 'How far?')).toBe(true)
      expect(steers).toHaveLength(1)
      expect(await store.askWhileRunning(pane, 'How far?')).toBe(true)
      expect(steers).toHaveLength(2)
    })
  }

  test('keeps its id across a page reload', () => {
    const saved = new Map()
    const storage = { getItem: (key) => saved.get(key) ?? null, setItem: (key, value) => { saved.set(key, value) } }
    const pane = paneIn('ws')
    const first = createSendAttempts(storage)
    first.idFor(pane, 'composer', 'deploy it', () => 'one')
    // Still on its way: the cached box is empty, so nothing is left to retry.
    expect(createSendAttempts(storage).isRetry(pane, 'composer', 'deploy it')).toBe(false)
    first.unconfirmed(pane, 'composer')
    const reloaded = createSendAttempts(storage)
    expect(reloaded.idFor(pane, 'composer', 'deploy it', () => 'two')).toBe('one')
    reloaded.forget(pane, 'composer')
    expect(createSendAttempts(storage).idFor(pane, 'composer', 'deploy it', () => 'two')).toBe('two')
  })

  test('the companion panel and line prompts keep the id too', async () => {
    const pane = paneIn('verde-companions')
    lose = 1
    expect(await store.sendPromptTo(pane, 'deploy it')).toBe(false)
    expect(await store.sendPromptTo(pane, 'deploy it')).toBe(true)
    expect(starts).toHaveLength(2)
    expect(ran).toHaveLength(1)
  })

  test('an edited message, and the same words after an accepted one, are new', async () => {
    const pane = paneIn('ws')
    lose = 1
    await send(pane, 'deploy it')
    await send(pane, 'deploy it tomorrow')
    expect(ran.map((row) => row.prompt)).toEqual(['deploy it', 'deploy it tomorrow'])
    expect(new Set(starts.map((row) => row.turn_id)).size).toBe(2)
  })

  test('the same words typed again after emptying the box are new', async () => {
    const pane = paneIn('ws')
    lose = 1
    await send(pane, 'continue')
    store.forgetUnconfirmedSend(pane, 'composer')
    await send(pane, 'continue')
    expect(ran).toHaveLength(2)
  })
})
