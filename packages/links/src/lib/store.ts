import { origin, type Env, type Link } from '../env'
import { validSlug } from './slug'

export const lookup = (env: Env, slug: string) =>
  env.DB.prepare('SELECT * FROM links WHERE slug=?').bind(slug).first<Link>()

const cacheKey = (env: Env, slug: string) => origin(env, slug) + '/.verde/link'
export const invalidate = (env: Env, slug: string) => caches.default.delete(cacheKey(env, slug))

export async function publicLink(env: Env, slug: string): Promise<Link | 404 | 410 | 451> {
  if (!validSlug(slug)) return 404
  const link = await cachedLink(env, slug)
  if (!link || link.status === 'pending') return 404
  if (link.status === 'deleted' || link.status === 'expired' || link.expires_at <= Date.now())
    return 410
  if (link.status === 'disabled') return 451
  return link.status === 'active' ? link : 404
}

async function cachedLink(env: Env, slug: string) {
  const key = cacheKey(env, slug)
  const hit = await caches.default.match(key)
  if (hit) return hit.json<Link>()
  const link = await lookup(env, slug)
  if (link?.status === 'active' && link.expires_at > Date.now()) {
    await caches.default.put(
      key,
      Response.json(link, { headers: { 'Cache-Control': 'public, max-age=30' } }),
    )
  }
  return link
}

// Place directly after the conditional update in a D1 batch.
export function audit(
  env: Env,
  actor: string,
  action: string,
  target: string,
  detail: string | null = null,
) {
  return env.DB.prepare(
    `INSERT INTO audit_log(at,actor,action,target,detail)
    SELECT ?,?,?,?,? WHERE changes()>0`,
  ).bind(Date.now(), actor, action, target, detail)
}

// Updated links keep each version under '<root>.v<n>-<id>/' and a staged update's manifest
// under '<root>.update/'. User paths never start with '.v' or '.update' (only '.well-known').
const versioned = /\.v(\d+)-[a-z0-9]+\/$/
export const rootPrefix = (link: Pick<Link, 'storage_prefix'>) =>
  link.storage_prefix.replace(versioned, '')
export const linkVersion = (link: Pick<Link, 'storage_prefix'>) =>
  Number(versioned.exec(link.storage_prefix)?.[1] ?? 1)

export async function removeObjects(env: Env, link: Link) {
  await invalidate(env, link.slug)
  for (;;) {
    const page = await env.BUCKET.list({ prefix: rootPrefix(link), limit: 1000 })
    if (page.objects.length) await env.BUCKET.delete(page.objects.map((o) => o.key))
    if (!page.truncated) break
  }
  await env.DB.prepare('DELETE FROM files WHERE slug=?').bind(link.slug).run()
}
