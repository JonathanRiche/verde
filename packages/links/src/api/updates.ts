// In-place updates: the owning device replaces a live link's files under the same slug.
// A staged version uploads to its own prefix and goes live in one D1 batch at finalize.
// Finalize refreshes the expiry to now + the lifetime (24h), never past MAX_LIFETIME_SECONDS
// (7 days) after the first publish. Every version is uploaded afresh, so no R2 object outlives
// the bucket's two-day lifecycle rule while its link is still live.
import { limit, origin, type Asset, type Env, type Link } from '../env'
import { manifest } from '../lib/limits'
import { decodePath } from '../lib/paths'
import { scanPages } from '../lib/scan'
import { audit, invalidate, linkVersion, lookup, rootPrefix } from '../lib/store'
import { day, iso } from '../lib/time'
import { fail, invalid, json } from './errors'

interface Staged {
  id: string
  version: number
  base: string // the storage prefix this update replaces
  prefix: string
  kind: Link['kind']
  title: string | null
  primary: string | null
  total: number
  ttl: number
  assets: Asset[]
}

const stagedKey = (link: Link) => rootPrefix(link) + '.update/manifest.json'
const alphabet = 'abcdefghijkmnpqrstuvwxyz23456789'
export const validUpdateId = (id: string) => /^[a-km-np-z2-9]{12}$/.test(id)

function updateId() {
  const bytes = crypto.getRandomValues(new Uint8Array(12))
  return Array.from(bytes, (b) => alphabet[b % alphabet.length]).join('')
}

/** Bytes the device published in the last day, with this link counted at its new size. */
async function deviceBytes(env: Env, link: Link, total: number) {
  const own = link.created_at > Date.now() - day ? link.total_bytes : 0
  return (await todaysBytes(env, link.device_id)) - own + total
}

async function todaysBytes(env: Env, device: string) {
  return (
    (await env.DB.prepare(
      'SELECT coalesce(sum(total_bytes),0) AS used FROM links WHERE device_id=? AND created_at>?',
    )
      .bind(device, Date.now() - day)
      .first<number>('used')) ?? 0
  )
}

async function removePrefix(env: Env, prefix: string) {
  for (;;) {
    const page = await env.BUCKET.list({ prefix, limit: 1000 })
    if (page.objects.length) await env.BUCKET.delete(page.objects.map((o) => o.key))
    if (!page.truncated) break
  }
}

/** The latest expiry a free link can reach: MAX_LIFETIME_SECONDS after its first publish. */
export const lifetimeEnd = (env: Env, link: Link) =>
  link.created_at + limit(env, 'MAX_LIFETIME_SECONDS') * 1000

/** The expiry a finalize at `now` would set: refreshed, capped by the lifetime, never earlier. */
export const refreshedExpiry = (env: Env, link: Link, ttl: number, now: number) =>
  Math.max(link.expires_at, Math.min(now + ttl * 1000, lifetimeEnd(env, link)))

function updatable(link: Link) {
  if (link.status === 'disabled') fail('disabled', 'This link was removed.')
  if (link.status !== 'active') fail('conflict', 'Finish publishing the link before updating it.')
}

export async function createUpdate(req: Request, env: Env, link: Link) {
  updatable(link)
  const body = await json(req)
  // The same file, size and name checks as a fresh publish. The slug, and so any name, stays.
  const { kind, title, assets, total, primary, ttl } = manifest(body, env)
  const version = linkVersion(link) + 1
  const updates = limit(env, 'MAX_UPDATES')
  if (version - 1 > updates)
    fail('quota_exceeded', `Free links can be updated ${updates} times. Publish a new link instead.`)
  if (Date.now() >= lifetimeEnd(env, link))
    fail('lifetime_exceeded', `Free links can be kept for ${limit(env, 'MAX_LIFETIME_SECONDS') / 86400} days. Publish a new link instead.`)
  if ((await deviceBytes(env, link, total)) > limit(env, 'DEVICE_BYTES'))
    fail('quota_exceeded', 'Daily upload quota exceeded.')
  const id = updateId()
  const staged: Staged = {
    id,
    version,
    base: link.storage_prefix,
    prefix: rootPrefix(link) + `.v${version}-${id}/`,
    kind: kind as Link['kind'],
    // Omitting the title keeps the current one; null clears it.
    title: 'title' in body ? title : link.title,
    primary,
    total,
    ttl,
    assets,
  }
  // One staged update per link: a new one replaces any unfinished one.
  const previous = await env.BUCKET.get(stagedKey(link))
  if (previous) await removePrefix(env, (await previous.json<Staged>()).prefix)
  await env.BUCKET.put(stagedKey(link), JSON.stringify(staged))
  return Response.json(
    {
      slug: link.slug,
      url: origin(env, link.slug) + '/',
      status: link.status,
      kind,
      version,
      // Unchanged until finalize, which refreshes it (see refreshed_expires_at).
      expires_at: iso(link.expires_at),
      refreshed_expires_at: iso(refreshedExpiry(env, link, ttl, Date.now())),
      max_expires_at: iso(lifetimeEnd(env, link)),
      update_id: id,
      upload_base: `${origin(env)}/api/v1/links/${link.slug}/updates/${id}/files/`,
      missing: assets.map((f) => f.path),
    },
    { status: 201 },
  )
}

async function staged(env: Env, link: Link, id: string) {
  updatable(link)
  const object = await env.BUCKET.get(stagedKey(link))
  const update = object ? await object.json<Staged>() : null
  if (!update || update.id !== id)
    fail('conflict', 'This update was replaced by a newer one or has already finished.')
  if (update.base !== link.storage_prefix) fail('conflict', 'The link changed after this update started.')
  return update
}

export async function uploadUpdate(req: Request, env: Env, link: Link, id: string, raw: string) {
  const update = await staged(env, link, id)
  const path = decodePath(raw)
  if (!path) invalid('Invalid path.')
  const file = update.assets.find((f) => f.path === path)
  if (!file) invalid('Undeclared path.')
  if (req.headers.get('Content-Length') !== String(file.size)) invalid('Incorrect Content-Length.')
  try {
    await env.BUCKET.put(update.prefix + path, req.body ?? '', { sha256: file.sha256 })
  } catch (err) {
    if (/checksum|digest|sha-?256|10037/i.test(String(err))) invalid('Incorrect SHA-256.')
    throw err
  }
  return Response.json({ path, size: file.size })
}

export async function finalizeUpdate(env: Env, link: Link, id: string) {
  const update = await staged(env, link, id)
  const uploaded = new Map<string, number>()
  let cursor: string | undefined
  do {
    const page = await env.BUCKET.list({ prefix: update.prefix, limit: 1000, cursor })
    for (const o of page.objects) uploaded.set(o.key.slice(update.prefix.length), o.size)
    cursor = page.truncated ? page.cursor : undefined
  } while (cursor)
  if (update.assets.some((f) => uploaded.get(f.path) !== f.size))
    fail('conflict', 'Upload all files before finalizing.')
  const pages = update.assets
    .filter((f) => f.content_type === 'text/html')
    .map((f) => f.path)
    .sort((a, b) => Number(b === update.primary) - Number(a === update.primary) || (a < b ? -1 : 1))
  await scanPages(env, update.prefix, pages)

  const db = env.DB
  const old = await db
    .prepare('SELECT path FROM files WHERE slug=?')
    .bind(link.slug)
    .all<{ path: string }>()
  const now = Date.now()
  const live = `EXISTS (SELECT 1 FROM links WHERE slug=?1 AND storage_prefix=?2)`
  const statements = [
    db
      .prepare(
        `UPDATE links SET storage_prefix=?2,kind=?3,title=?4,primary_path=?5,file_count=?6,total_bytes=?7,
        expires_at=max(expires_at,min(?9+?12,created_at+?13))
      WHERE slug=?1 AND storage_prefix=?8 AND status='active' AND expires_at>?9 AND created_at+?13>?9
      AND (SELECT coalesce(sum(l.total_bytes),0) FROM links l
           WHERE l.device_id=links.device_id AND l.created_at>?10)
        - (CASE WHEN created_at>?10 THEN total_bytes ELSE 0 END) + ?7 <= ?11
      RETURNING *`,
      )
      .bind(
        link.slug,
        update.prefix,
        update.kind,
        update.title,
        update.primary,
        update.assets.length,
        update.total,
        update.base,
        now,
        now - day,
        limit(env, 'DEVICE_BYTES'),
        update.ttl * 1000,
        limit(env, 'MAX_LIFETIME_SECONDS') * 1000,
      ),
    audit(env, link.device_id, 'update', link.slug, 'v' + update.version),
    db.prepare(`DELETE FROM files WHERE slug=?1 AND ${live}`).bind(link.slug, update.prefix),
  ]
  for (let i = 0; i < update.assets.length; i += 100) {
    statements.push(
      db
        .prepare(
          `INSERT INTO files(slug,path,size,sha256,content_type,uploaded_at)
        SELECT ?1,value->>'path',value->>'size',value->>'sha256',value->>'content_type',?3
        FROM json_each(?4) WHERE ${live}`,
        )
        .bind(link.slug, update.prefix, now, JSON.stringify(update.assets.slice(i, i + 100))),
    )
  }
  const [result] = await db.batch<Link>(statements)
  if (!result.results.length) {
    const current = await lookup(env, link.slug)
    if (!current || current.storage_prefix !== update.base)
      fail('conflict', 'The link changed after this update started.')
    if (current.expires_at <= now || current.status !== 'active')
      fail('gone', 'Link no longer available.')
    if (now >= lifetimeEnd(env, current))
      fail('lifetime_exceeded', 'This link reached its lifetime limit. Publish a new link instead.')
    fail('quota_exceeded', 'Daily upload quota exceeded.')
  }
  // The new version is live. Retire the replaced one and drop cached link metadata.
  await env.BUCKET.delete(stagedKey(link))
  const keys = old.results.map((f) => link.storage_prefix + f.path)
  for (let i = 0; i < keys.length; i += 1000) await env.BUCKET.delete(keys.slice(i, i + 1000))
  await invalidate(env, link.slug)
  return result.results[0]
}
