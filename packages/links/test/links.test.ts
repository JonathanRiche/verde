import { beforeEach, expect, it } from 'vitest'
import {
  applyD1Migrations,
  createExecutionContext,
  createScheduledController,
  type D1Migration,
} from 'cloudflare:test'
import { env as bindings } from 'cloudflare:workers'
import worker from '../src'
import { defaults, type Env } from '../src/env'
import { hex, utf8 } from '../src/lib/ip'
import { encodePath } from '../src/lib/paths'
import { day } from '../src/lib/time'
import { automaticName, explicitName, MAX_NAME, nameProblem, normalizeName } from '../src/lib/names'
import { newSlug, validSlug } from '../src/lib/slug'

const base = 'http://localhost:8787'
const admin = 'test-admin'
const token = (byte: number) =>
  'vld_' +
  btoa(String.fromCharCode(byte).repeat(32)).slice(0, -1).replaceAll('+', '-').replaceAll('/', '_')
const owner = token(1)
let env: Env
beforeEach(async () => {
  const local = bindings as Env & { MIGRATIONS: D1Migration[] }
  env = { ...local }
  await applyD1Migrations(env.DB, local.MIGRATIONS)
  await env.DB.batch(
    ['files', 'links', 'devices', 'reports', 'audit_log'].map((table) =>
      env.DB.prepare('DELETE FROM ' + table),
    ),
  )
})

function send(
  url: string,
  method = 'GET',
  body?: string,
  auth = owner,
  ip = '192.0.2.1',
  type = 'application/json',
) {
  const headers: Record<string, string> = {
    Authorization: 'Bearer ' + auth,
    'CF-Connecting-IP': ip,
    'Content-Type': type,
  }
  if (body !== undefined) headers['Content-Length'] = String(utf8.encode(body).length)
  return worker.fetch(new Request(url, { method, body, headers }), env, createExecutionContext())
}
const api = (path: string, method = 'GET', body?: unknown, auth = owner, ip?: string) =>
  send(base + '/api/v1' + path, method, JSON.stringify(body), auth, ip)
const hash = async (s: string) => hex(await crypto.subtle.digest('SHA-256', utf8.encode(s)))
const asset = async (path: string, s: string) => ({
  path,
  size: utf8.encode(s).length,
  sha256: await hash(s),
})
type Pending = { slug: string; url: string; upload_base: string; missing: string[] }
async function expectJson<T>(res: Response, status = 200) {
  const body = await res.json<T>()
  expect(res.status, JSON.stringify(body)).toBe(status)
  return body
}
async function pending(files: Record<string, string>, kind = 'site', title?: string) {
  const manifest = await Promise.all(Object.entries(files).map(([p, s]) => asset(p, s)))
  const link = await expectJson<Pending>(
    await api('/links', 'POST', { kind, files: manifest, title }),
    201,
  )
  expect(link.missing).toEqual(Object.keys(files))
  return link
}
const finish = (link: Pending) => api('/links/' + link.slug + '/finalize', 'POST')
async function uploaded(files: Record<string, string>, kind = 'site', title?: string) {
  const link = await pending(files, kind, title)
  for (const [path, s] of Object.entries(files)) {
    expect(await expectJson(await send(link.upload_base + encodePath(path), 'PUT', s))).toEqual({
      path,
      size: utf8.encode(s).length,
    })
  }
  return link
}
async function publish(files: Record<string, string>, kind = 'site', title?: string) {
  const link = await uploaded(files, kind, title)
  expect(await expectJson(await finish(link))).toMatchObject({
    status: 'active',
    kind,
    slug: link.slug,
    url: link.url,
    plan: 'free',
    file_count: Object.keys(files).length,
  })
  return link
}

it('routes apex, www and unknown hosts separately', async () => {
  for (const [key, value] of Object.entries(defaults)) expect(env[key as keyof Env]).toBe(value)
  expect(await expectJson(await api('/health'))).toEqual({ ok: true })
  expect((await send('http://www.localhost:8787/terms?q=1')).headers.get('Location')).toBe(
    base + '/terms?q=1',
  )
  expect((await send('http://admin.localhost:8787/')).status).toBe(404)
  expect((await api('/links', 'GET', undefined, 'invalid')).status).toBe(401)
  expect(await (await send(base + '/report?link=%22%3E%3Cscript%3E')).text()).toContain(
    '&quot;&gt;&lt;script&gt;',
  )
})

it('publishes a site, injects a closed badge, resolves directories and custom errors', async () => {
  const link = await publish(
    {
      'index.html': '<body>Hi</body>',
      'a/index.html': 'Child',
      'a.js': 'hello',
      'page.html': 'Page',
      '404.html': 'Oops',
    },
    'site',
    '<script>bad</script>',
  )
  const res = await send(link.url)
  expect(res.headers.get('Content-Security-Policy')).toBe(
    "form-action 'none'; connect-src 'self'; base-uri 'self'; object-src 'none'; frame-ancestors 'none'",
  )
  expect(res.headers.get('X-Content-Type-Options')).toBe('nosniff')
  expect(res.headers.get('X-Robots-Tag')).toBe('noindex, nofollow')
  expect(res.headers.get('Cache-Control')).toBe('public, no-cache')
  const html = await res.text()
  expect(html).toContain('shadowrootmode="closed"')
  expect(html).not.toContain('<script')
  expect(html).toContain('type="checkbox" id="collapse"')
  expect(html).toContain('label for="collapse"')
  expect(html).toContain('prefers-color-scheme: dark')
  expect(html).toContain('title="expires in ')
  expect(html).toContain('https://openverde.ai/?ref=verde-links')
  expect(html).toContain(base + '/open/' + link.slug)
  expect(html.match(/target="_top" rel="noopener"/g)).toHaveLength(3)
  expect(html).toContain('&lt;script&gt;bad')
  expect(html).toContain(base + '/report?link=' + link.slug)
  expect(html).toContain('</verde-badge></body>')
  expect((await send(link.url + 'a')).status).toBe(301)
  expect(await (await send(link.url + 'a/')).text()).toContain('Child')
  expect(await (await send(link.url + 'page')).text()).toContain('Page')
  expect((await send(link.url + 'a.js')).headers.get('Content-Type')).toMatch(/^text\/javascript/)
  const missing = await send(link.url + 'missing')
  expect(missing.status).toBe(404)
  expect(await missing.text()).toContain('Oops')
  expect(await (await send(link.url + 'api/v1/health')).text()).toContain('Oops')
  expect(await expectJson(await api('/links'))).toMatchObject({ links: [{ slug: link.slug }] })
  expect(await expectJson(await api('/links/' + link.slug))).toMatchObject({ status: 'active' })
  expect((await send(link.upload_base + 'a.js', 'PUT', 'hello')).status).toBe(409)
})

it('rejects wrong checksums, lengths, and missing files, permits retry', async () => {
  const link = await pending({ 'a.txt': 'ok' })
  expect((await send(link.url)).status).toBe(404)
  expect((await finish(link)).status).toBe(409)
  for (const [path, s] of [
    ['b.txt', 'ok'],
    ['a.txt', 'nope'],
    ['a.txt', 'no'],
  ]) {
    expect(await expectJson(await send(link.upload_base + path, 'PUT', s), 400)).toMatchObject({
      error: { code: 'invalid_request' },
    })
  }
  for (let i = 0; i < 2; i++)
    expect((await send(link.upload_base + 'a.txt', 'PUT', 'ok')).status).toBe(200)
  expect((await finish(link)).status).toBe(200)
})

it.each([
  ['x.png', '<img '],
  ['x.svg', '<img '],
  ['x.webm', '<video '],
  ['x.mp3', '<audio '],
  ['x.pdf', '<iframe '],
  ['x.json', '<pre '],
  ['x.md', '<pre '],
  ['x.ts', '<pre '],
  ['x.zip', ''],
  ['x.unknown', ''],
])('previews or downloads %s', async (name, tag) => {
  const link = await publish({ [name]: 'data' }, 'file')
  const html = await (await send(link.url)).text()
  expect(html).toContain('SHA-256')
  expect(html).toContain('<verde-badge>')
  if (tag) expect(html).toContain(tag)
  else expect(html).not.toMatch(/<(iframe|pre|img|video|audio) /)
  const raw = await send(link.url + name)
  expect(raw.headers.get('Content-Security-Policy')).toBe(
    name === 'x.pdf'
      ? "frame-ancestors 'self'"
      : "sandbox; default-src 'none'; img-src 'self'; media-src 'self'; style-src 'unsafe-inline'",
  )
  expect(raw.headers.has('Content-Disposition')).toBe(name === 'x.zip')
  expect(new TextDecoder().decode(await raw.arrayBuffer())).toBe('data')
  expect((await send(link.url + name + '?download=1')).headers.get('Content-Disposition')).toMatch(
    /^attachment/,
  )
})

it('escapes filenames, titles and preview text, and caps previews', async () => {
  const name = '<img onerror="bad"> #?.txt'
  const link = await publish({ [name]: '<script>alert(1)</script>' }, 'file', '"><svg onload=bad>')
  const html = await (await send(link.url)).text()
  // Our own logo is the only markup allowed; nothing user-supplied may become a tag.
  expect(html.replaceAll(/<svg class="logo"[^>]*>/g, '')).not.toMatch(/<(img|svg|script)/)
  expect(html).toContain('&lt;img onerror=&quot;bad&quot;&gt;')
  expect(html).toContain('&lt;script&gt;')
  expect(html).toContain('&lt;svg onload=bad&gt;')
  env.TEXT_PREVIEW_BYTES = '2'
  expect(await (await send(link.url)).text()).not.toContain('<pre ')
})

it('lists only immediate children and safely encodes names', async () => {
  const link = await publish({ 'sub/<foo>.txt': 'abc', 'b.txt': 'b' })
  const root = await (await send(link.url)).text()
  expect(root).toContain('<verde-badge>')
  expect(root).toContain('href="/sub/"')
  expect(root).not.toContain('foo%3E.txt')
  const sub = await (await send(link.url + 'sub/')).text()
  expect(sub).toContain('href="/sub/%3Cfoo%3E.txt"')
  expect(sub).toContain('&lt;foo&gt;')
})

it('uses a single root HTML file and appends a badge to fragments', async () => {
  const link = await publish({ 'report.html': 'Hello' })
  expect(await (await send(link.url)).text()).toMatch(/Hello.*Shared with Verde/s)
})

it.each([
  '',
  '../a',
  'a/./b',
  'a//b',
  'a/',
  '/etc',
  'a\\b',
  'a\u0000b',
  'a\u001fb',
  '.env',
  'sub/.git/a',
  'a'.repeat(513),
])('rejects invalid path %j', async (path) => {
  expect((await api('/links', 'POST', { kind: 'file', files: [await asset(path, '')] })).status).toBe(
    400,
  )
})
it('rejects case collisions and permits .well-known and empty uploads', async () => {
  expect(
    (await api('/links', 'POST', { kind: 'site', files: [await asset('A', ''), await asset('a', '')] }))
      .status,
  ).toBe(400)
  await publish({ '.well-known/example': '' })
})

it.each(['setup.EXE', 'a.msi', 'x.dmg', 'test.apk', 'file.iso'])('blocks %s', async (path) => {
  expect(
    await expectJson(await api('/links', 'POST', { kind: 'site', files: [await asset(path, '')] }), 422),
  ).toMatchObject({ error: { code: 'content_policy' } })
})
it.each([
  '<INPUT TYPE=PASSWORD>',
  "<input Type = 'passWord'>",
  '<input autocomplete="current-password">',
])('rejects %s at finalize', async (html) => {
  const link = await uploaded({ 'form.html': html })
  expect(await expectJson(await finish(link), 422)).toMatchObject({ error: { code: 'content_policy' } })
  expect((await send(link.url)).status).toBe(404)
})

it('applies the free-tier CSP to SVG and XML documents served from a site', async () => {
  const link = await publish({
    'index.html': '<body>Hi</body>',
    'login.svg': '<svg xmlns="http://www.w3.org/2000/svg"><foreignObject><form></form></foreignObject></svg>',
    'page.xml': '<html xmlns="http://www.w3.org/1999/xhtml"><form></form></html>',
  })
  for (const path of ['login.svg', 'page.xml']) {
    const res = await send(link.url + path)
    expect(res.status).toBe(200)
    expect(res.headers.get('Content-Security-Policy')).toContain("form-action 'none'")
    expect(res.headers.get('Content-Security-Policy')).toContain("connect-src 'self'")
  }
})

it('refuses HTML the finalize scan would not cover instead of skipping it', async () => {
  env.SCAN_BYTES = '8'
  const big = { kind: 'site', files: [await asset('index.html', '<p>padding</p>')] }
  expect(await expectJson(await api('/links', 'POST', big), 422)).toMatchObject({
    error: { code: 'content_policy' },
  })
  env.SCAN_BYTES = defaults.SCAN_BYTES
  env.SCAN_FILES = '1'
  const many = { kind: 'site', files: [await asset('a.html', 'a'), await asset('b.html', 'b')] }
  expect(await expectJson(await api('/links', 'POST', many), 422)).toMatchObject({
    error: { code: 'content_policy' },
  })
})

it('normalizes NFD paths from the client to NFC for manifest, upload and serving', async () => {
  const nfd = 'cafe\u0301.txt'
  const link = await expectJson<Pending>(
    await api('/links', 'POST', { kind: 'file', files: [await asset(nfd, 'hi')] }),
    201,
  )
  expect(link.missing).toEqual(['caf\u00e9.txt'])
  expect((await send(link.upload_base + encodePath(nfd), 'PUT', 'hi')).status).toBe(200)
  expect((await finish(link)).status).toBe(200)
  expect(await (await send(link.url + encodePath(nfd))).text()).toBe('hi')
  expect(await (await send(link.url + encodePath('caf\u00e9.txt'))).text()).toBe('hi')
})

it('limits device count atomically and does not refund deletes', async () => {
  env.DEVICE_LINKS = '1'
  const data = { kind: 'file', files: [await asset('x', 'x')] }
  const responses = await Promise.all([api('/links', 'POST', data), api('/links', 'POST', data)])
  expect(responses.map((r) => r.status).sort()).toEqual([201, 429])
  const { slug } = await responses.find((r) => r.status === 201)!.json<Pending>()
  expect((await api('/links/' + slug, 'DELETE')).status).toBe(200)
  expect((await api('/links', 'POST', data)).status).toBe(429)
  await env.DB.prepare('UPDATE links SET created_at=created_at-?')
    .bind(day + 1)
    .run()
  await pending({ x: 'x' })
})

it('limits device bytes, IP counts, link size, file size and file count', async () => {
  const data = { kind: 'site', files: [await asset('a', 'aa'), await asset('b', 'bb')] }
  for (const field of ['MAX_FILES', 'MAX_FILE_BYTES', 'MAX_LINK_BYTES'] as const) {
    env[field] = field === 'MAX_LINK_BYTES' ? '3' : '1'
    expect((await api('/links', 'POST', data)).status).toBe(413)
    env[field] = defaults[field]
  }
  env.DEVICE_BYTES = '5'
  await pending({ a: 'aa' })
  expect(await expectJson(await api('/links', 'POST', data), 429)).toMatchObject({
    error: { code: 'quota_exceeded' },
  })
  env.IP_LINKS = '1'
  expect((await api('/links', 'POST', data, token(2))).status).toBe(429)
})

it('groups IPv6 by /64, limits new devices, and stores only hashes', async () => {
  env.IP_NEW_DEVICES = '1'
  expect((await api('/links', 'GET', undefined, owner, '2001:db8::1')).status).toBe(200)
  expect((await api('/links', 'GET', undefined, token(2), '2001:db8:0:0:1::2')).status).toBe(429)
  expect((await api('/links', 'GET', undefined, token(2), '2001:db8:0:1::2')).status).toBe(200)
  const row = await env.DB.prepare('SELECT * FROM devices ORDER BY created_at LIMIT 1').first()
  expect(row?.id).toBe('dev_' + (await hash('\x01'.repeat(32))).slice(0, 32))
  expect(row?.created_ip_hash).toMatch(/^[0-9a-f]{32}$/)
})

it('requires the owner to delete and clears cached content and storage', async () => {
  const link = await publish({ x: 'hi' })
  await (await send(link.url)).text()
  const path = '/links/' + link.slug
  expect((await api(path, 'DELETE', undefined, token(2))).status).toBe(403)
  expect((await api(path, 'DELETE')).status).toBe(200)
  expect((await send(link.url)).status).toBe(410)
  expect(await env.BUCKET.head('free/' + link.slug + '/x')).toBeNull()
})

it('requires admin auth, disables, restores and blocks a device', async () => {
  const link = await publish({ x: 'x' })
  const path = '/admin/links/' + link.slug
  expect((await api(path + '/disable', 'POST', { reason: 'spam' })).status).toBe(401)
  expect((await api(path + '/disable', 'POST', { reason: 'spam' }, admin)).status).toBe(200)
  expect((await send(link.url)).status).toBe(451)
  expect((await api(path + '/enable', 'POST', {}, admin)).status).toBe(200)
  expect((await send(link.url)).status).toBe(200)
  const id = await env.DB.prepare('SELECT id FROM devices').first('id')
  expect((await api('/admin/devices/' + id + '/block', 'POST', {}, admin)).status).toBe(200)
  expect((await send(link.url)).status).toBe(451)
  expect(await expectJson(await api('/links'), 403)).toMatchObject({ error: { code: 'blocked' } })
})

it('deduplicates JSON and form reports and disables after three distinct reporters', async () => {
  const link = await publish({ x: 'x' })
  for (const ip of ['192.0.2.1', '192.0.2.1', '192.0.2.2']) {
    expect((await api('/reports', 'POST', { link: link.url, reason: 'spam' }, '', ip)).status).toBe(202)
  }
  expect((await send(link.url)).status).toBe(200)
  const res = await send(
    base + '/api/v1/reports',
    'POST',
    'reason=spam&link=' + link.slug,
    '',
    '192.0.2.3',
    'application/x-www-form-urlencoded',
  )
  expect(res.status).toBe(303)
  expect((await send(link.url)).status).toBe(451)
  const queue = await expectJson<{ reports: unknown[] }>(
    await api('/admin/reports?status=open', 'GET', undefined, admin),
  )
  expect(queue.reports).toHaveLength(3)
  expect(
    await env.DB.prepare(
      "SELECT action FROM audit_log WHERE actor='system:reports' ORDER BY id DESC",
    ).first('action'),
  ).toBe('disable')
})

it('enforces exact expiry and cron removes expired and abandoned objects then purges history', async () => {
  const link = await publish({ x: 'hi' })
  await api('/reports', 'POST', { link: link.slug, reason: 'spam' })
  await env.DB.prepare('UPDATE links SET expires_at=?').bind(Date.now()).run()
  expect((await send(link.url)).status).toBe(410)
  expect((await api('/links/' + link.slug)).status).toBe(410)
  const stale = await uploaded({ y: 'hi' })
  await env.DB.prepare('UPDATE links SET created_at=created_at-3600001 WHERE slug=?')
    .bind(stale.slug)
    .run()
  const cron = (scheduledTime: number) =>
    worker.scheduled(createScheduledController({ scheduledTime }), env)
  await cron(Date.now())
  expect(await env.BUCKET.head('free/' + link.slug + '/x')).toBeNull()
  expect(await env.BUCKET.head('free/' + stale.slug + '/y')).toBeNull()
  expect(
    await env.DB.prepare('SELECT status FROM links WHERE slug=?').bind(link.slug).first('status'),
  ).toBe('expired')
  expect(await env.DB.prepare('SELECT * FROM files').first()).toBeNull()
  await cron(Date.now() + 32 * day)
  expect(await env.DB.prepare('SELECT * FROM links').first()).toBeNull()
  expect(await env.DB.prepare('SELECT * FROM reports').first()).toBeNull()
})

it('persists all 1000 files in a single manifest and clamps the requested lifetime', async () => {
  const file = await asset('x', 'x')
  const files = Array.from({ length: 1000 }, (_, i) => ({ ...file, path: 'assets/' + i + '.txt' }))
  const link = await expectJson<Pending & { expires_at: string }>(
    await api('/links', 'POST', { kind: 'site', files, ttl_seconds: 999999 }),
    201,
  )
  expect(link.missing).toHaveLength(1000)
  expect(link.expires_at).toHaveLength(20)
  expect(Date.parse(link.expires_at)).toBeLessThanOrEqual(Date.now() + day)
  expect(Date.parse(link.expires_at)).toBeGreaterThan(Date.now() + day - 10000)
  expect(
    await env.DB.prepare('SELECT count(*) FROM files WHERE slug=?').bind(link.slug).first('count(*)'),
  ).toBe(1000)
  expect((await finish(link)).status).toBe(409)
})

it('revalidates content with an ETag so updates show on the next load', async () => {
  const link = await publish({ 'a.htm': 'hello' })
  const res = await send(link.url)
  expect(res.headers.get('Cache-Control')).toBe('public, no-cache')
  const etag = res.headers.get('ETag')!
  expect(etag).toMatch(/^W\/"[0-9a-f]{32}-v1-site-free-0-24h"$/)
  const download = await send(link.url + 'a.htm?download=1')
  expect(download.headers.get('ETag')).toMatch(/^W\/"[0-9a-f]{32}-v1-site-free-0"$/)
  expect(await res.text()).toContain('hello')
  const again = await worker.fetch(
    new Request(link.url, { headers: { 'If-None-Match': `"other", ${etag}` } }),
    env,
    createExecutionContext(),
  )
  expect(again.status).toBe(304)
  expect(again.headers.get('ETag')).toBe(etag)
  expect(await again.text()).toBe('')
})

it('does not let an admin reactivate a still pending link by disabling and enabling it', async () => {
  const link = await pending({ 'a.html': 'hello' })
  for (const action of ['disable', 'enable']) {
    expect(
      (await api('/admin/links/' + link.slug + '/' + action, 'POST', { reason: 'review' }, admin))
        .status,
    ).toBe(409)
  }
  expect((await send(link.url)).status).toBe(404)
})

const anonymous = (path: string, agent = 'Desktop') =>
  worker.fetch(
    new Request(base + path, { headers: { 'User-Agent': agent } }),
    env,
    createExecutionContext(),
  )

it.each([
  ['free', 1, true],
  ['account', 0, true],
  ['account', 1, false],
] as const)('renders branding for plan %s with hide_badge=%i as %s', async (plan, hide, full) => {
  const link = await publish({ 'index.html': '<body>Hi</body>' })
  await env.DB.prepare('UPDATE links SET plan=?, hide_badge=? WHERE slug=?')
    .bind(plan, hide, link.slug)
    .run()
  const html = await (await send(link.url)).text()
  expect(html).toContain(base + '/report?link=' + link.slug)
  expect(html.includes('Shared with Verde')).toBe(full)
  expect(html.includes('/open/' + link.slug)).toBe(full)
  expect(html.match(/<a /g)).toHaveLength(full ? 3 : 1)
})

it('opens a public link from a script-free desktop or phone landing page', async () => {
  const { slug } = await publish({ 'a.txt': 'hello' }, 'file', '"><script>bad</script>')
  const path = '/open/' + slug
  const res = await anonymous(path + '?slug=other&extra=1')
  expect(res.status).toBe(200)
  expect(res.headers.get('Content-Security-Policy')).toContain("default-src 'none'")
  expect(res.headers.get('X-Robots-Tag')).toContain('noindex')
  const html = await res.text()
  expect(html).toContain('&quot;&gt;&lt;script&gt;bad&lt;/script&gt;')
  expect(html).not.toContain('<script')
  expect(html).toContain(slug + '.localhost:8787 · file · 1 file · 5 B · expires in')
  expect(html).toContain('href="verde://links/open?slug=' + slug + '">Open in Verde</a>')
  expect(html).not.toContain('paired computer')
  expect(html).toContain('Nothing runs automatically')
  expect(html).toContain('mailto:abuse@verdeai.link')
  expect(html).toContain('curl -fsSL https://openverde.ai/install.sh | sh')
  expect(html).toContain('irm https://openverde.ai/install.ps1 | iex')
  expect(html.match(/https:\/\/openverde.ai\/#install/g)).toHaveLength(3)
  expect(html.match(/https:\/\/openverde.ai\/#mobile/g)).toHaveLength(2)
  expect(html).not.toContain('No Verde app yet?')
  for (const agent of ['iPhone', 'iPad', 'Android']) {
    const mobile = await (await anonymous(path, agent)).text()
    expect(mobile).toContain('Open in the Verde app')
    expect(mobile).toContain('the app sends it to your paired computer')
  }
  const play = 'https://play.google.com/store/apps/details?id=dev.verdeai.app'
  const android = await (await anonymous(path, 'Mozilla/5.0 (Linux; Android 16; Pixel Fold)')).text()
  expect(android).toContain(
    `href="intent://links/open?slug=${slug}#Intent;scheme=verde;package=dev.verdeai.app;` +
      `S.browser_fallback_url=${encodeURIComponent(play)};end">Open in the Verde app</a>`,
  )
  expect(android).toContain(`No Verde app yet? <a href="${play}">Get it on Google Play</a>`)
  expect(android).not.toContain('verde://')
  const iphone = await (await anonymous(path, 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_1 like Mac OS X)')).text()
  expect(iphone).toContain(`href="verde://links/open?slug=${slug}">Open in the Verde app</a>`)
  expect(iphone).toContain('No Verde app yet? <a href="https://openverde.ai/#mobile">Get Verde for iPhone</a>')
  const bad = await anonymous(path + '%22%3E%3Cscript%3E')
  expect(bad.status).toBe(404)
  expect(await bad.text()).not.toContain('verde://')
})

it('serves verified app link files for the phone apps on the apex only', async () => {
  const links = await anonymous('/.well-known/assetlinks.json')
  expect(links.status).toBe(200)
  expect(links.headers.get('Content-Type')).toBe('application/json')
  const [statement] = await links.json<Array<Record<string, any>>>()
  expect(statement.relation).toEqual(['delegate_permission/common.handle_all_urls'])
  expect(statement.target.namespace).toBe('android_app')
  expect(statement.target.package_name).toBe('dev.verdeai.app')
  expect(statement.target.sha256_cert_fingerprints).toHaveLength(2)
  for (const print of statement.target.sha256_cert_fingerprints)
    expect(print).toMatch(/^(?:[0-9A-F]{2}:){31}[0-9A-F]{2}$/)
  const apple = await anonymous('/.well-known/apple-app-site-association')
  expect(apple.status).toBe(200)
  expect(apple.headers.get('Content-Type')).toBe('application/json')
  const [detail] = (await apple.json<{ applinks: { details: Array<Record<string, any>> } }>()).applinks.details
  expect(detail.appIDs).toEqual(['38GQPVTPNT.dev.verdeai.app'])
  expect(detail.components).toEqual([{ '/': '/open/*', comment: 'Open a Verde Link in the app' }])
  expect(detail.paths).toEqual(['/open/*'])
  const { url } = await publish({ 'index.html': 'Hi' })
  expect((await send(url + '.well-known/assetlinks.json')).status).toBe(404)
  expect((await send(base + '/.well-known/assetlinks.json', 'POST', '{}')).status).toBe(404)
})

it('returns only public manifest fields and downloads site HTML byte for byte', async () => {
  const path = 'a b/café #?.html'
  const body = '<body>Verde 🍃</body>\r\n'
  const { slug, url } = await publish({ [path]: body, 'index.html': 'Hi' }, 'site', 'Example')
  const route = '/api/v1/links/' + slug
  expect((await anonymous(route)).status).toBe(401)
  const { expires_at } = await expectJson<{ expires_at: string }>(await api('/links/' + slug))
  const res = await anonymous(route + '/manifest')
  expect(res.headers.get('Cache-Control')).toBe('public, max-age=30')
  const download_url = url + 'a%20b/caf%C3%A9%20%23%3F.html?download=1'
  expect(await expectJson(res)).toEqual({
    slug,
    url,
    title: 'Example',
    kind: 'site',
    expires_at,
    file_count: 2,
    total_bytes: utf8.encode(body).length + 2,
    version: 1,
    files: [
      { ...(await asset(path, body)), content_type: 'text/html', download_url },
      {
        ...(await asset('index.html', 'Hi')),
        content_type: 'text/html',
        download_url: url + 'index.html?download=1',
      },
    ],
  })
  const raw = await send(download_url)
  expect(raw.status).toBe(200)
  expect(raw.headers.get('Content-Disposition')).toMatch(/^attachment/)
  expect(raw.headers.get('Content-Security-Policy')).toContain('sandbox')
  const bytes = await raw.arrayBuffer()
  expect(new TextDecoder().decode(bytes)).not.toContain('verde-badge')
  expect(hex(await crypto.subtle.digest('SHA-256', bytes))).toBe(await hash(body))
  for (const prefix of ['', 'a%20b/']) {
    const directory = await send(url + prefix + '?download=1')
    expect(directory.headers.has('Content-Disposition')).toBe(false)
    expect(await directory.text()).toContain('<verde-badge>')
  }
})

it('uses the same public access rules for landing pages and manifests', async () => {
  async function check(slug: string, status: number, code: string) {
    expect((await anonymous('/open/' + slug)).status).toBe(status)
    const res = await anonymous('/api/v1/links/' + slug + '/manifest')
    expect(await expectJson(res, status)).toMatchObject({ error: { code } })
  }
  await check('abcdefghij', 404, 'not_found')
  const link = await uploaded({ x: 'x' })
  await check(link.slug, 404, 'not_found')
  expect((await finish(link)).status).toBe(200)
  await api('/admin/links/' + link.slug + '/disable', 'POST', { reason: 'spam' }, admin)
  await check(link.slug, 451, 'disabled')
  await api('/links/' + link.slug, 'DELETE')
  await check(link.slug, 410, 'gone')
  const expired = await publish({ y: 'y' })
  await env.DB.prepare('UPDATE links SET expires_at=? WHERE slug=?')
    .bind(Date.now(), expired.slug)
    .run()
  await check(expired.slug, 410, 'gone')
})

it('uses the real Verde mark in the badge, the /open page and page headers', async () => {
  const mark = 'M155 18.46 297.5 100.73v164.54L155 347.54'
  const link = await publish({ 'index.html': '<body>Hi</body>', 'notes.txt': 'n' })
  const site = await (await send(link.url)).text()
  expect(site.split(mark).length - 1).toBe(2) // badge brand + collapsed state
  expect(site).not.toContain('class="leaf"')
  const open = await (await send(base + '/open/' + link.slug)).text()
  expect(open).toContain(mark)
  expect(open).toContain('aria-hidden="true"')
  expect(open).not.toMatch(/<script/i)
  const listing = await (await send(link.url + 'missing-dir/')).text()
  expect(listing).toContain(mark)
})

it('normalizes names and refuses brands, phishing terms, look-alikes and reserved labels', () => {
  expect(normalizeName('  My Portfolio!! (2026) ')).toBe('my-portfolio-2026')
  expect(normalizeName('Café Crème_v2')).toBe('cafe-creme-v2')
  expect(normalizeName("Jonathan's Demo")).toBe('jonathans-demo')
  expect(normalizeName('Jonathan’s Demo')).toBe('jonathans-demo')
  expect(normalizeName('раураl')).toBe('l') // Cyrillic look-alikes are dropped; only the Latin l survives
  expect(normalizeName('a'.repeat(30) + ' ' + 'b'.repeat(30))).toBe('a'.repeat(30))
  expect(normalizeName('x'.repeat(80))).toHaveLength(MAX_NAME)
  for (const ok of ['my-portfolio', 'pineapple-cake', 'metadata-viewer', 'purchase-flow', 'docs-site', 'design-system', 'sign-up-form', 'dev-log', 'my-app'])
    expect(nameProblem(ok), ok).toBe('')
  for (const bad of [
    'paypal', 'paypal-com', 'secure-paypal', 'pay-pal-login', 'paypa1', 'g00gle-drive', 'my-gmail-backup', 'apple',
    'apple-id', 'appleid', 'applelogin', 'chase-alerts', 'login', 'sign-in', 'signin-page', 'verify-now', 'my-account',
    'secure-files', 'crypto-wallet', 'support-team', 'example-com', 'shop-co-uk', 'www-example', 'http-site', 'www',
    'admin', 'verde', 'open', 'verdeai-team', 'openverde',
  ])
    expect(nameProblem(normalizeName(bad)), bad).not.toBe('')
  expect(explicitName('PayPal Login')).toHaveProperty('problem')
  expect(explicitName('My Portfolio')).toEqual({ name: 'my-portfolio' })
  expect(explicitName('')).toEqual({ name: '' })
  expect(explicitName('!!!')).toHaveProperty('problem')
  expect(automaticName('PayPal Login Clone')).toBe('clone')
  expect(automaticName('notes.md')).toBe('notes')
  expect(automaticName('example.com')).toBe('example')
  expect(automaticName('sign in')).toBe('')
  expect(automaticName('my-docs')).toBe('my-docs')
})

it('accepts legacy and named slugs only in the issued shapes', () => {
  for (const ok of ['k7m2q9xw4t', 'my-portfolio-k3x9q2ab', 'a-23456789', 'x'.repeat(MAX_NAME) + '-abcdefgh'])
    expect(validSlug(ok), ok).toBe(true)
  for (const bad of ['k7m2q9xw4', 'my-portfolio', 'my-portfolio-k3x9q2a', '-k3x9q2ab', 'my--folio-k3x9q2ab', 'My-site-k3x9q2ab', 'site-k3x9q2a0', 'x'.repeat(MAX_NAME + 1) + '-abcdefgh', 'www'])
    expect(validSlug(bad), bad).toBe(false)
  expect(newSlug()).toMatch(/^[a-km-np-z2-9]{10}$/)
  expect(newSlug('my-site')).toMatch(/^my-site-[a-km-np-z2-9]{8}$/)
})

it('issues named URLs from name or name_hint and serves them', async () => {
  const manifest = [await asset('index.html', '<!doctype html><p>named</p>')]
  const create = (body: Record<string, unknown>) => api('/links', 'POST', { kind: 'site', files: manifest, ...body })
  const explicit = await expectJson<Pending>(await create({ name: 'My Portfolio!', title: 'Ignored Title' }), 201)
  expect(explicit.slug).toMatch(/^my-portfolio-[a-km-np-z2-9]{8}$/)
  expect(explicit.url).toBe(`http://${explicit.slug}.localhost:8787/`)
  const hinted = await expectJson<Pending>(await create({ name_hint: 'pricing-calculator', title: 'Other' }), 201)
  expect(hinted.slug).toMatch(/^pricing-calculator-[a-km-np-z2-9]{8}$/)
  const blocked = await expectJson<Pending>(await create({ name_hint: 'Secure PayPal Login' }), 201)
  expect(blocked.slug).toMatch(/^[a-km-np-z2-9]{10}$/) // every word was blocked, so the link stays unnamed
  const titled = await expectJson<Pending>(await create({ title: 'Juniper demo' }), 201)
  expect(titled.slug).toMatch(/^[a-km-np-z2-9]{10}$/) // a title alone never names a link (older clients)
  const unnamed = await expectJson<Pending>(await create({ name: '', title: 'Has a title' }), 201)
  expect(unnamed.slug).toMatch(/^[a-km-np-z2-9]{10}$/)
  const plain = await expectJson<Pending>(await create({}), 201)
  expect(plain.slug).toMatch(/^[a-km-np-z2-9]{10}$/)

  for (const name of ['paypal-login', 'apple-id', 'example-com', 'www', '!!!'])
    expect((await expectJson<{ error: { code: string } }>(await create({ name }), name === '!!!' ? 422 : 422)).error.code).toBe('name_not_allowed')
  expect((await expectJson<{ error: { code: string } }>(await create({ name: 'x'.repeat(121) }), 400)).error.code).toBe('invalid_request')

  await send(explicit.upload_base + 'index.html', 'PUT', '<!doctype html><p>named</p>')
  await expectJson(await finish(explicit))
  const page = await send(explicit.url)
  expect(page.status).toBe(200)
  expect(await page.text()).toContain('named')
  expect((await send(`${base}/open/${explicit.slug}`)).status).toBe(200)
  expect((await expectJson<{ slug: string }>(await send(`${base}/api/v1/links/${explicit.slug}/manifest`))).slug).toBe(explicit.slug)
  expect((await send(`http://${explicit.slug.slice(0, -1)}2.localhost:8787/`)).status).toBe(404)
})

// The response checks of the Zig client released before named links (commit 704ce4d5, cli/links.zig):
// every response must be a JSON object, and the created slug must be exactly ten random characters.
const releasedClientSlug = /^[abcdefghijkmnpqrstuvwxyz23456789]{10}$/
async function releasedClientPublish(files: Record<string, string>, title?: string) {
  const manifest = await Promise.all(Object.entries(files).map(([p, s]) => asset(p, s)))
  const body: Record<string, unknown> = { kind: 'site', files: manifest }
  if (title !== undefined) body.title = title // the released client never sends name or name_hint
  const created = await (await api('/links', 'POST', body)).json<Record<string, unknown>>()
  if (typeof created !== 'object' || typeof created.slug !== 'string' || !releasedClientSlug.test(created.slug))
    throw new Error('InvalidLinksResponse: ' + JSON.stringify(created))
  const link = base + '/api/v1/links/' + created.slug
  for (const [path, s] of Object.entries(files)) {
    const put = await (await send(link + '/files/' + encodePath(path), 'PUT', s)).json()
    if (typeof put !== 'object' || put === null) throw new Error('InvalidLinksResponse')
  }
  return (await send(link + '/finalize', 'POST', '')).json<Record<string, unknown>>()
}

it('keeps publishing compatible with clients released before named links', async () => {
  for (const title of [undefined, 'Juniper demo', 'My Portfolio', 'Secure PayPal Login', 'notes.md']) {
    const result = await releasedClientPublish({ 'index.html': '<!doctype html><p>compat</p>' }, title)
    expect(result.status, String(title)).toBe('active')
    expect(String(result.slug)).toMatch(releasedClientSlug)
  }
})

type Update = Pending & { update_id: string; version: number; expires_at: string }
async function startUpdate(
  slug: string,
  files: Record<string, string>,
  extra: Record<string, unknown> = {},
  auth = owner,
) {
  const manifest = await Promise.all(Object.entries(files).map(([p, s]) => asset(p, s)))
  return api('/links/' + slug + '/updates', 'POST', { kind: 'site', files: manifest, ...extra }, auth)
}
async function uploadUpdate(update: Update, files: Record<string, string>) {
  for (const [path, s] of Object.entries(files))
    await expectJson(await send(update.upload_base + encodePath(path), 'PUT', s))
}
const finishUpdate = (update: Update, auth = owner) =>
  api(`/links/${update.slug}/updates/${update.update_id}/finalize`, 'POST', undefined, auth)
const objectKeys = async (slug: string) =>
  (await env.BUCKET.list({ prefix: 'free/' + slug + '/' })).objects.map((o) => o.key)

it('updates a live link in place for its owner', async () => {
  const link = await publish({ 'index.html': '<h1>v1</h1>', 'old.css': 'a{}' }, 'site', 'First')
  const before = await expectJson<{ expires_at: string; version: number }>(await api('/links/' + link.slug))
  expect(before.version).toBe(1)
  const v2 = { 'index.html': '<h1>v2</h1>', 'app.js': 'console.log(2)' }
  const update = await expectJson<Update>(await startUpdate(link.slug, v2), 201)
  expect(update).toMatchObject({
    slug: link.slug,
    url: link.url,
    version: 2,
    expires_at: before.expires_at,
    missing: ['index.html', 'app.js'],
  })
  expect(update.update_id).toMatch(/^[a-km-np-z2-9]{12}$/)
  expect(update.upload_base).toBe(`${base}/api/v1/links/${link.slug}/updates/${update.update_id}/files/`)
  await uploadUpdate(update, v2)
  // Nothing changes for visitors until the new version is finalized.
  expect(await (await send(link.url)).text()).toContain('<h1>v1</h1>')
  expect((await send(link.url + 'app.js')).status).toBe(404)
  const done = await expectJson<{ expires_at: string; previous_expires_at: string }>(await finishUpdate(update))
  expect(done).toMatchObject({
    slug: link.slug,
    status: 'active',
    title: 'First',
    file_count: 2,
    version: 2,
    previous_expires_at: before.expires_at,
  })
  expect(Date.parse(done.expires_at)).toBeGreaterThanOrEqual(Date.parse(before.expires_at))
  const page = await send(link.url)
  expect(await page.text()).toContain('<h1>v2</h1>')
  expect(page.headers.get('ETag')).toContain('-v2-')
  expect(await (await send(link.url + 'app.js')).text()).toBe('console.log(2)')
  expect((await send(link.url + 'old.css')).status).toBe(404)
  const manifest = await expectJson<{ version: number; files: unknown[] }>(
    await anonymous(`/api/v1/links/${link.slug}/manifest`),
  )
  expect(manifest.version).toBe(2)
  expect(manifest.files).toHaveLength(2)
  // The replaced version and the staged manifest are gone; only version 2 remains.
  const keys = await objectKeys(link.slug)
  expect(keys.sort()).toEqual(
    ['app.js', 'index.html'].map((p) => `free/${link.slug}/.v2-${update.update_id}/${p}`).sort(),
  )
  // A later update can retitle the link and replace version 2 the same way.
  const v3 = await expectJson<Update>(await startUpdate(link.slug, { 'a.txt': 'three' }, { kind: 'file', title: 'Third' }), 201)
  await uploadUpdate(v3, { 'a.txt': 'three' })
  expect(await expectJson(await finishUpdate(v3))).toMatchObject({ version: 3, kind: 'file', title: 'Third' })
  expect(await (await send(link.url + 'a.txt')).text()).toBe('three')
  expect((await objectKeys(link.slug)).every((k) => k.includes(`.v3-${v3.update_id}/`))).toBe(true)
  // Deleting the link removes every version.
  await expectJson(await api('/links/' + link.slug, 'DELETE'))
  expect(await objectKeys(link.slug)).toEqual([])
})

it('lets only the owner update a live link and runs the publish checks', async () => {
  const link = await publish({ 'index.html': '<h1>v1</h1>' })
  const files = { 'index.html': '<h1>v2</h1>' }
  expect((await startUpdate(link.slug, files, {}, token(2))).status).toBe(403)
  const named = await startUpdate(link.slug, files, { name: 'PayPal Login' })
  expect(named.status).toBe(422)
  expect((await named.json<{ error: { code: string } }>()).error.code).toBe('name_not_allowed')
  expect((await startUpdate(link.slug, { '../x.html': 'x' })).status).toBe(400)
  expect((await startUpdate(link.slug, { 'setup.exe': 'x' }, { kind: 'file' })).status).toBe(422)

  const update = await expectJson<Update>(await startUpdate(link.slug, files), 201)
  expect((await finishUpdate(update, token(2))).status).toBe(403)
  expect((await finishUpdate(update)).status).toBe(409) // nothing uploaded yet
  // A newer update replaces an unfinished one.
  const newer = await expectJson<Update>(await startUpdate(link.slug, files), 201)
  const stale = await send(update.upload_base + 'index.html', 'PUT', files['index.html'])
  expect(stale.status).toBe(409)
  await uploadUpdate(newer, files)
  expect((await finishUpdate(update)).status).toBe(409)
  expect((await send(base + `/api/v1/links/${link.slug}/updates/not-an-id/finalize`, 'POST')).status).toBe(404)

  const phishing = { 'index.html': '<form><input type="password"></form>' }
  const bad = await expectJson<Update>(await startUpdate(link.slug, phishing), 201)
  await uploadUpdate(bad, phishing)
  expect((await finishUpdate(bad)).status).toBe(422)
  expect(await (await send(link.url)).text()).toContain('<h1>v1</h1>')

  env.MAX_UPDATES = '1'
  const first = await expectJson<Update>(await startUpdate(link.slug, files), 201)
  await uploadUpdate(first, files)
  await expectJson(await finishUpdate(first))
  expect((await startUpdate(link.slug, files)).status).toBe(429)
  env.MAX_UPDATES = '50'

  const draft = await pending({ 'a.html': 'draft' })
  expect((await startUpdate(draft.slug, files)).status).toBe(409)
  await env.DB.prepare("UPDATE links SET status='disabled' WHERE slug=?").bind(link.slug).run()
  expect((await startUpdate(link.slug, files)).status).toBe(451)
  await env.DB.prepare("UPDATE links SET status='active', expires_at=? WHERE slug=?")
    .bind(Date.now() - 1, link.slug)
    .run()
  expect((await startUpdate(link.slug, files)).status).toBe(410)
})

it('refreshes the expiry on update, capped at the lifetime limit from first publish', async () => {
  const link = await publish({ 'index.html': 'v1' })
  const files = { 'index.html': 'v2' }
  const hour = 3600_000
  const age = async (created: number, expires: number) =>
    env.DB.prepare('UPDATE links SET created_at=?, expires_at=? WHERE slug=?')
      .bind(created, expires, link.slug)
      .run()
  const update = async () => {
    const started = await expectJson<Update & { refreshed_expires_at: string; max_expires_at: string }>(
      await startUpdate(link.slug, files),
      201,
    )
    await uploadUpdate(started, files)
    const done = await expectJson<{ expires_at: string; previous_expires_at: string; max_expires_at: string }>(
      await finishUpdate(started),
    )
    expect(done.max_expires_at).toBe(started.max_expires_at)
    return { started, done }
  }
  // Published 20 hours ago: an update moves the expiry to a fresh 24 hours from now.
  const created = Date.now() - 20 * hour
  await age(created, created + day)
  const { started, done } = await update()
  expect(started.expires_at).toBe(new Date(created + day).toISOString().replace(/\.\d+Z$/, 'Z'))
  expect(done.previous_expires_at).toBe(started.expires_at)
  expect(Date.parse(done.expires_at)).toBeGreaterThan(Date.now() + day - 10_000)
  expect(Date.parse(done.expires_at)).toBeLessThanOrEqual(Date.now() + day)
  expect(Date.parse(done.max_expires_at)).toBe(Math.floor((created + 7 * day) / 1000) * 1000)
  // Six and a half days in, the refresh stops at seven days after the first publish.
  const old = Date.now() - 6.5 * day
  await age(old, Date.now() + hour)
  expect(Date.parse((await update()).done.expires_at)).toBe(Math.floor((old + 7 * day) / 1000) * 1000)
  // Past the limit the link keeps serving until it expires, but can't be updated.
  await age(Date.now() - 7 * day - 1, Date.now() + hour)
  const refused = await startUpdate(link.slug, files)
  expect(refused.status).toBe(410)
  expect((await refused.json<{ error: { code: string } }>()).error.code).toBe('lifetime_exceeded')
  expect((await send(link.url)).status).toBe(200)
})

it('serves updated text file preview even when link metadata cache still holds the old prefix', async () => {
  const link = await publish({ 'note.txt': 'version one' }, 'file')
  const first = await send(link.url)
  expect(first.status).toBe(200)
  expect(await first.text()).toContain('version one')

  // Capture the cached v1 link metadata (as another edge colo would still hold for up to 30s).
  const cacheKey = new URL(link.url).origin + '/.verde/link'
  const cachedV1 = await caches.default.match(cacheKey)
  expect(cachedV1).not.toBeUndefined()
  const staleCopy = cachedV1!.clone()

  const update = await expectJson<Update>(
    await startUpdate(link.slug, { 'note.txt': 'version two' }, { kind: 'file' }),
    201,
  )
  await uploadUpdate(update, { 'note.txt': 'version two' })
  await expectJson(await finishUpdate(update))

  // Simulate another colo whose 30s link cache has not expired yet.
  await caches.default.put(cacheKey, staleCopy)

  const second = await send(link.url)
  expect(second.status).toBe(200)
  expect(await second.text()).toContain('version two')
})
