import { Database } from 'bun:sqlite'
import { expect, test } from 'bun:test'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'

import {
  clientKind,
  installStats,
  isAuthorized,
  parseInstallPing,
  parseWindow,
  recordInstallPing,
  recordScriptRequest,
  requestPlatform,
} from './install-metrics'

/** Just enough of D1's API over bun:sqlite for the metrics module. */
function fakeD1() {
  const sqlite = new Database(':memory:')
  sqlite.exec(readFileSync(join(import.meta.dir, '../../migrations/0001_install_metrics.sql'), 'utf8'))
  const prepare = (sql: string, args: unknown[] = []) => ({
    bind: (...next: unknown[]) => prepare(sql, next),
    all: async () => ({ results: sqlite.query(sql).all(...(args as never[])) }),
    first: async () => sqlite.query(sql).get(...(args as never[])) ?? null,
    run: async () => (sqlite.query(sql).run(...(args as never[])), { success: true }),
  })
  const db = {
    prepare: (sql: string) => prepare(sql),
    batch: async (statements: ReturnType<typeof prepare>[]) => {
      const out = []
      for (const statement of statements) out.push(await statement.all())
      return out
    },
  }
  return { sqlite, db: db as unknown as D1Database }
}

const DAY1 = Date.parse('2026-12-16T10:00:00Z')
const DAY2 = Date.parse('2026-12-17T10:00:00Z')

function scriptRequest(ip: string, ua: string, cf: Record<string, string>) {
  const request = new Request('https://verdeai.dev/install.sh', {
    headers: { 'cf-connecting-ip': ip, 'user-agent': ua },
  })
  Object.defineProperty(request, 'cf', { value: cf })
  return request
}

const toronto = { country: 'CA', region: 'Ontario', city: 'Toronto' }
const berlin = { country: 'DE', region: 'Land Berlin', city: 'Berlin' }

test('counts requests and daily-salted devices without storing IPs or user agents', async () => {
  const { sqlite, db } = fakeD1()
  await recordScriptRequest(db, scriptRequest('203.0.113.5', 'curl/8.5.0', toronto), DAY1)
  await recordScriptRequest(db, scriptRequest('203.0.113.5', 'curl/8.5.0', toronto), DAY1 + 1000)
  await recordScriptRequest(db, scriptRequest('198.51.100.7', 'Wget/1.21.4 (linux-gnu)', berlin), DAY1 + 2000)
  await recordScriptRequest(db, scriptRequest('203.0.113.5', 'curl/8.5.0', toronto), DAY2)

  const dump = JSON.stringify(sqlite.query('SELECT * FROM install_script_requests').all())
  expect(dump).not.toContain('203.0.113.5')
  expect(dump).not.toContain('curl/8.5.0')
  // Only the current day's salt survives.
  expect(sqlite.query('SELECT day FROM install_daily_salts').all()).toEqual([{ day: '2026-12-17' }])

  const day1 = await installStats(db, parseWindow(new URL('https://x/?day=2026-12-16'), DAY2) as never)
  expect(day1.script_requests.total).toBe(3)
  expect(day1.estimated_unique_devices.total).toBe(2)
  expect(day1.script_requests.by_country).toEqual([{ key: 'CA', count: 2 }, { key: 'DE', count: 1 }])
  expect(day1.estimated_unique_devices.by_city).toEqual([
    { key: 'CA / Ontario / Toronto', count: 1 },
    { key: 'DE / Land Berlin / Berlin', count: 1 },
  ])
  expect(day1.script_requests.by_os).toEqual([{ key: 'unknown', count: 2 }, { key: 'linux', count: 1 }])
  expect(day1.script_requests.by_client).toEqual([{ key: 'curl', count: 2 }, { key: 'wget', count: 1 }])

  // Devices are per-day estimates: the same machine on two days counts twice.
  const both = await installStats(db, { from: DAY1 - 86_400_000, to: DAY2 + 1 })
  expect(both.script_requests.total).toBe(4)
  expect(both.estimated_unique_devices.total).toBe(3)
})

test('counts each install ID once, in the window of its first completion', async () => {
  const { db } = fakeD1()
  const ping = (body: string, cf: Record<string, string>, ts: number) => {
    const request = new Request('https://verdeai.dev/api/install-ping', { method: 'POST' })
    Object.defineProperty(request, 'cf', { value: cf })
    return recordInstallPing(db, request, parseInstallPing(body)!, ts)
  }
  const a = 'a'.repeat(32)
  const b = 'b'.repeat(32)
  await ping(`id=${a}&kind=new&os=linux&arch=x86_64&version=0.1.200`, toronto, DAY1)
  await ping(`id=${a}&kind=reinstall&os=linux&arch=x86_64&version=0.1.200`, toronto, DAY1 + 1)
  await ping(`id=${b}&kind=new&os=macos&arch=arm64&version=v0.1.200`, berlin, DAY1 + 2)
  await ping(`id=${a}&kind=update&os=linux&arch=x86_64&version=0.1.201`, toronto, DAY2)

  const day1 = await installStats(db, { from: DAY1 - 1, to: DAY1 + 86_400_000 - 36_000_000 })
  expect(day1.completed_installs.total).toBe(2)
  expect(day1.completed_installs.by_os).toEqual([{ key: 'linux', count: 1 }, { key: 'macos', count: 1 }])
  expect(day1.completed_installs.by_region).toEqual([{ key: 'CA / Ontario', count: 1 }, { key: 'DE / Land Berlin', count: 1 }])
  expect(day1.completion_pings.total).toBe(3)
  expect(day1.completion_pings.distinct_install_ids).toBe(2)

  const day2 = await installStats(db, { from: DAY2 - 1, to: DAY2 + 1 })
  expect(day2.completed_installs.total).toBe(0)
  expect(day2.completion_pings.by_kind).toEqual([{ key: 'update', count: 1 }])
})

test('rejects malformed pings', () => {
  const id = 'c'.repeat(32)
  expect(parseInstallPing(`id=${id}&kind=new&os=linux&arch=x86_64&version=1.2.3`)).not.toBeNull()
  for (const body of [
    `id=short&kind=new&os=linux&arch=x86_64&version=1`,
    `id=${id}&kind=other&os=linux&arch=x86_64&version=1`,
    `id=${id}&kind=new&os=windows&arch=x86_64&version=1`,
    `id=${id}&kind=new&os=linux&arch=riscv&version=1`,
    `id=${id}&kind=new&os=linux&arch=x86_64&version=${'9'.repeat(40)}`,
    `id=${id}&kind=new&os=linux&arch=x86_64&version=1;drop`,
  ]) {
    expect(parseInstallPing(body)).toBeNull()
  }
})

test('derives client and platform from what the request reveals', () => {
  const url = new URL('https://verdeai.dev/install.sh')
  expect(clientKind('curl/8.5.0')).toBe('curl')
  expect(clientKind('Googlebot/2.1')).toBe('bot')
  expect(requestPlatform(url, 'curl/8.5.0')).toEqual({ os: 'unknown', arch: 'unknown' })
  expect(requestPlatform(url, 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)')).toEqual({ os: 'macos', arch: 'unknown' })
  expect(requestPlatform(new URL('https://x/install.sh?os=linux&arch=arm64'), 'curl/8')).toEqual({ os: 'linux', arch: 'arm64' })
})

test('parses stats windows and requires the bearer token', async () => {
  const now = Date.parse('2026-12-17T14:00:00Z')
  expect(parseWindow(new URL('https://x/?day=yesterday'), now)).toEqual({
    from: Date.parse('2026-12-16T00:00:00Z'),
    to: Date.parse('2026-12-17T00:00:00Z'),
  })
  expect(parseWindow(new URL('https://x/?from=2026-12-01'), now)).toEqual({ from: Date.parse('2026-12-01T00:00:00Z'), to: now })
  expect(typeof parseWindow(new URL('https://x/?day=nope'), now)).toBe('string')
  expect(typeof parseWindow(new URL('https://x/'), now)).toBe('string')

  const req = (auth?: string) => new Request('https://x/', { headers: auth ? { authorization: auth } : {} })
  expect(await isAuthorized(req('Bearer s3cret'), 's3cret')).toBe(true)
  expect(await isAuthorized(req('Bearer wrong'), 's3cret')).toBe(false)
  expect(await isAuthorized(req(), 's3cret')).toBe(false)
  expect(await isAuthorized(req('Bearer '), '')).toBe(false)
})
