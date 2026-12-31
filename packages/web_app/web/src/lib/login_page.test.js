// The login page's own script (`packages/web_app/src/login/page.js`), which is
// served as it is: here against a page of plain objects and a scripted gateway.
import { afterEach, describe, expect, test } from 'bun:test'

const source = await Bun.file(new URL('../../../src/login/page.js', import.meta.url)).text()
const settle = async () => { for (let i = 0; i < 40; i++) await Promise.resolve() }
const REQUEST = { ok: true, match_code: 'K7QD', expires_in_ms: 180000, link: 'verde://signin?x', qr: { size: 21, path: 'M0 0z' } }

/// `gateway(path)` answers `[status, body]`, or a promise of it.
function page(gateway, stored = null) {
  const elements = new Map()
  const element = (name) => {
    if (!elements.has(name)) {
      const listeners = {}
      elements.set(name, {
        dataset: { approval: 'yes' }, hidden: name === '#wait', disabled: false, checked: true, textContent: '', attributes: {},
        addEventListener: (type, run) => { listeners[type] = run },
        setAttribute(key, value) { this.attributes[key] = value },
        querySelector: () => element(`${name} button`),
        focus() {},
        press: async () => { const done = listeners.click(); await settle(); return done },
      })
    }
    return elements.get(name)
  }
  const kept = new Map(stored ? [['verde.web.signin', JSON.stringify(stored)]] : [])
  const calls = []
  const timers = new Map()
  let now = 1_000_000
  let next = 1
  const run = {
    $: element, calls, entered: false, kept,
    /// Moves the clock, running what falls due.
    async pass(ms) {
      const until = now + ms
      for (;;) {
        const due = [...timers].filter(([, timer]) => timer.at <= until).sort((a, b) => a[1].at - b[1].at)[0]
        if (!due) break
        const [id, timer] = due
        now = timer.at
        if (timer.every) timer.at += timer.every
        else timers.delete(id)
        timer.run()
        await settle()
      }
      now = until
      await settle()
    },
  }
  const later = (every) => (callback, ms) => { timers.set(next, { run: callback, at: now + ms, every: every ? ms : 0 }); return next++ }
  const clear = (id) => timers.delete(id)
  const window = {
    location: { replace: (to) => { expect(to).toBe('/'); run.entered = true } },
    setTimeout: later(false), setInterval: later(true), clearTimeout: clear, clearInterval: clear,
    matchMedia: () => ({ matches: true }),
  }
  const fetch = async (path) => {
    calls.push(path)
    const [status, body] = await gateway(path)
    if (status === 0) throw new Error('offline')
    return { status, ok: status >= 200 && status < 300, json: async () => body }
  }
  const store = { getItem: (key) => kept.get(key) ?? null, setItem: (key, value) => kept.set(key, value), removeItem: (key) => kept.delete(key) }
  new Function('window', 'document', 'sessionStorage', 'fetch', 'Date', source)(
    window, { querySelector: element, addEventListener: () => {}, hidden: false }, store, fetch, { now: () => now })
  return run
}

/// A gateway with one state: what `/status` says and whether the cookie works.
const gateway = (state) => async (path) => {
  if (path === '/auth/signin/request') return [202, REQUEST]
  if (path === '/auth/signin/resume') return [200, { ok: true, signed_in: false }]
  if (path === '/api/status') return [state.signedIn ? 200 : 401, {}]
  if (path === '/auth/signin/status') return state.status()
  return [state.down ? 503 : 200, { ok: true }]
}
const pending = [200, { ok: true, status: 'pending' }]
const approved = [200, { ok: true, status: 'approved' }]

let shown
afterEach(() => { shown = undefined })

describe('the login page', () => {
  test('waits with the code, and enters when it is approved', async () => {
    let answer = pending
    shown = page(gateway({ status: () => answer }))
    await settle()
    await shown.$('#start').press()
    expect(shown.$('#code').textContent).toBe('K7QD')
    expect(shown.$('#wait').hidden).toBe(false)
    expect(shown.$('#open').hidden).toBe(false)
    await shown.pass(4000)
    expect(shown.entered).toBe(false)
    answer = approved
    await shown.pass(2000)
    expect(shown.entered).toBe(true)
    expect(shown.kept.size).toBe(0)
  })

  test('an approval in the last moment still counts', async () => {
    let offline = true
    shown = page(gateway({ status: () => offline ? [0] : approved }))
    await settle()
    await shown.$('#start').press()
    await shown.pass(179_000)
    expect(shown.$('#wait').hidden).toBe(false)
    offline = false
    await shown.pass(1000)
    expect(shown.entered).toBe(true)
  })

  test('ends when nobody answers, also without a connection', async () => {
    for (const status of [() => [200, { ok: true, status: 'expired' }], () => [0]]) {
      shown = page(gateway({ status }))
      await settle()
      await shown.$('#start').press()
      await shown.pass(195_000)
      expect(shown.entered).toBe(false)
      expect(shown.$('#status').textContent).toBe('Nobody answered in time.')
      expect(shown.$('#ask').hidden).toBe(false)
    }
  })

  test('another tab took the approval: this one enters too', async () => {
    shown = page(gateway({ signedIn: true, status: () => [404, { error: 'unknown_sign_in' }] }))
    await settle()
    await shown.$('#start').press()
    await shown.pass(2000)
    expect(shown.entered).toBe(true)
  })

  test('a tab that comes back late asks before it says anything', async () => {
    shown = page(gateway({ status: () => approved }), { ...REQUEST, until: 1_000_000 - 5000 })
    await settle()
    expect(shown.entered).toBe(true)
  })

  test('cancelling waits for the answer that is under way, and undoes a yes', async () => {
    for (const down of [false, true]) {
      let answer
      const state = { down, status: () => new Promise((resolve) => { answer = resolve }) }
      shown = page(gateway(state))
      await settle()
      await shown.$('#start').press()
      await shown.pass(2000)
      const cancelled = shown.$('#cancel').press()
      await settle()
      expect(shown.calls).not.toContain('/auth/signin/cancel')
      expect(shown.$('#start').disabled).toBe(true)
      answer(approved)
      await cancelled
      await settle()
      expect(shown.calls.slice(-2)).toEqual(['/auth/signin/cancel', '/auth/signout'])
      expect(shown.entered).toBe(false)
      expect(shown.$('#status').textContent.includes("couldn't undo")).toBe(down)
      expect(shown.$('#start').disabled).toBe(false)
    }
  })

  test('cancelling before an answer signs nobody out', async () => {
    shown = page(gateway({ signedIn: true, status: () => pending }))
    await settle()
    await shown.$('#start').press()
    await shown.$('#cancel').press()
    expect(shown.calls).toContain('/auth/signin/cancel')
    expect(shown.calls).not.toContain('/auth/signout')
    expect(shown.$('#status').textContent).toBe('')
  })
})
