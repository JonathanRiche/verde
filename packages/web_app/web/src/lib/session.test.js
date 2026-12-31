import { afterEach, expect, test } from 'bun:test'

import { checkSession, renewSession, signOut } from './session.ts'

const original_fetch = globalThis.fetch
afterEach(() => { globalThis.fetch = original_fetch })

const answering = (answers) => {
  const asked = []
  globalThis.fetch = async (path, init) => {
    asked.push(`${init.method ?? 'GET'} ${path}`)
    const answer = answers[path]
    if (!answer) throw new TypeError('offline')
    return Response.json(answer[1], { status: answer[0] })
  }
  return asked
}

test('a kept browser renews its session once for everyone who noticed', async () => {
  const asked = answering({ '/auth/signin/resume': [200, { ok: true, signed_in: true }] })
  let left = 0
  expect(await Promise.all([renewSession(() => left++), renewSession(() => left++)])).toEqual([true, true])
  expect(asked).toEqual(['POST /auth/signin/resume'])
  expect(left).toBe(0)
})

test('any other browser goes to the login page, but not when nobody answers', async () => {
  let left = 0
  // A gateway without Tailscale refuses: only the host token helps there.
  for (const answer of [[200, { ok: true, signed_in: false }], [403, {}], [404, {}]]) {
    answering({ '/auth/signin/resume': answer })
    expect(await renewSession(() => left++)).toBe(false)
  }
  expect(left).toBe(3)
  for (const answer of [undefined, [503, {}], [429, {}]]) {
    answering({ '/auth/signin/resume': answer })
    expect(await renewSession(() => left++)).toBe(false)
  }
  expect(left).toBe(3)
})

test('a refused socket leads to the login page only when the session is over', async () => {
  let left = 0
  for (const status of [200, 403, 503]) {
    answering({ '/api/status': [status, {}] })
    expect(await checkSession(() => left++)).toBe(false)
  }
  expect(left).toBe(0)
  answering({ '/api/status': [401, {}], '/auth/signin/resume': [200, { signed_in: false }] })
  await checkSession(() => left++)
  expect(left).toBe(1)
})

test('signing out leaves the page only once the gateway did it', async () => {
  let left = 0
  answering({ '/auth/signout': [503, {}] })
  await expect(signOut(() => left++)).rejects.toThrow()
  expect(left).toBe(0)
  answering({ '/auth/signout': [200, { ok: true }] })
  await signOut(() => left++)
  expect(left).toBe(1)
})
