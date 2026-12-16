import { limit, origin, reportUrl, type Asset, type Env, type Link } from '../env'
import { explainLimit, manifest } from '../lib/limits'
import { encodePath } from '../lib/paths'
import { newSlug } from '../lib/slug'
import { day, iso } from '../lib/time'
import { audit, linkVersion, lookup, publicLink, removeObjects } from '../lib/store'
import { scan } from '../lib/scan'
import { authenticate } from './auth'
import { fail, json } from './errors'
import { upload } from './uploads'
import { createUpdate, finalizeUpdate, lifetimeEnd, uploadUpdate, validUpdateId } from './updates'

function details(env: Env, link: Link) {
  const { slug, status, kind, title, file_count, total_bytes, plan } = link
  return {
    slug,
    url: origin(env, slug) + '/',
    status,
    kind,
    title,
    file_count,
    total_bytes,
    created_at: iso(link.created_at),
    expires_at: iso(link.expires_at),
    report_url: reportUrl(env, slug),
    plan,
    version: linkVersion(link),
  }
}

export async function publicManifest(env: Env, slug: string) {
  const link = await publicLink(env, slug)
  if (link === 404) fail('not_found', 'Unknown link.')
  if (link === 410) fail('gone', 'Link no longer available.')
  if (link === 451) fail('disabled', 'This link was removed.')
  const { url, title, kind, expires_at, file_count, total_bytes } = details(env, link)
  const rows = await env.DB.prepare(
    'SELECT path,size,sha256,content_type FROM files WHERE slug=? ORDER BY path',
  )
    .bind(slug)
    .all<Asset>()
  const files = rows.results.map((file) => ({
    ...file,
    download_url: url + encodePath(file.path) + '?download=1',
  }))
  return Response.json(
    { slug, url, title, kind, expires_at, file_count, total_bytes, version: linkVersion(link), files },
    { headers: { 'Cache-Control': 'public, max-age=30' } },
  )
}

async function create(req: Request, env: Env, id: string, ip: string) {
  const { kind, title, name, assets, total, primary, ttl } = manifest(await json(req), env)
  const now = Date.now()
  const expires = Math.floor(now / 1000) * 1000 + ttl * 1000
  const db = env.DB
  for (let attempt = 0; attempt < 5; attempt++) {
    const slug = newSlug(name)
    const insert = db
      .prepare(
        `INSERT INTO links
      (slug,kind,title,device_id,status,storage_prefix,primary_path,file_count,total_bytes,created_at,expires_at,created_ip_hash)
      SELECT ?1,?2,?3,?4,'pending',?5,?6,?7,?8,?9,?10,?11
      WHERE EXISTS (SELECT 1 FROM devices WHERE id=?4 AND status='active')
      AND (SELECT count(*) < ?13 AND coalesce(sum(total_bytes),0)+?8 <= ?14
           FROM links WHERE device_id=?4 AND created_at>?12)
      AND (SELECT count(*) FROM links WHERE created_ip_hash=?11 AND created_at>?12) < ?15`,
      )
      .bind(
        slug,
        kind,
        title,
        id,
        'free/' + slug + '/',
        primary,
        assets.length,
        total,
        now,
        expires,
        ip,
        now - day,
        limit(env, 'DEVICE_LINKS'),
        limit(env, 'DEVICE_BYTES'),
        limit(env, 'IP_LINKS'),
      )
    const statements = [insert, audit(env, id, 'create', slug)]
    // json_each keeps the full manifest atomic without exceeding D1's parameter limit.
    for (let i = 0; i < assets.length; i += 100) {
      statements.push(
        db
          .prepare(
            `INSERT INTO files(slug,path,size,sha256,content_type)
        SELECT ?,value->>'path',value->>'size',value->>'sha256',value->>'content_type'
        FROM json_each(?) WHERE changes()>0`,
          )
          .bind(slug, JSON.stringify(assets.slice(i, i + 100))),
      )
    }
    try {
      const [result] = await db.batch(statements)
      if (!result.meta.changes) return explainLimit(env, id, ip, total, now)
    } catch (error) {
      if (String(error).includes('UNIQUE constraint failed: links.slug')) continue
      throw error
    }
    return Response.json(
      {
        slug,
        url: origin(env, slug) + '/',
        status: 'pending',
        kind,
        expires_at: iso(expires),
        upload_base: origin(env) + '/api/v1/links/' + slug + '/files/',
        missing: assets.map((f) => f.path),
      },
      { status: 201 },
    )
  }
  fail('internal', 'Could not allocate slug.')
}

async function finalize(env: Env, link: Link) {
  const db = env.DB
  const missing = await db
    .prepare('SELECT 1 FROM files WHERE slug=? AND uploaded_at IS NULL LIMIT 1')
    .bind(link.slug)
    .first()
  if (missing) fail('conflict', 'Upload all files before finalizing.')
  await scan(env, link)
  const [updated] = await db.batch<Link>([
    db
      .prepare(
        `UPDATE links SET status='active',activated_at=?1 WHERE slug=?2
      AND status='pending' AND expires_at>?1 RETURNING *`,
      )
      .bind(Date.now(), link.slug),
    audit(env, link.device_id, 'finalize', link.slug),
  ])
  if (!updated.results.length) fail('conflict', 'Link no longer pending.')
  return Response.json(details(env, updated.results[0]))
}

export async function links(req: Request, env: Env, path: string) {
  const { id, ip } = await authenticate(req, env)
  const method = req.method
  if (path === '/links') {
    if (method === 'POST') return create(req, env, id, ip)
    if (method === 'GET') {
      const rows = await env.DB.prepare(
        `SELECT * FROM links WHERE device_id=? AND status='active'
        AND expires_at>? ORDER BY created_at DESC`,
      )
        .bind(id, Date.now())
        .all<Link>()
      return Response.json({ links: rows.results.map((row) => details(env, row)) })
    }
  }
  const route =
    /^\/links\/([^/]+)(?:\/(finalize|files\/(.*)|updates(?:\/([^/]+)(?:\/(finalize|files\/(.*)))?)?))?$/.exec(
      path,
    )
  if (!route) fail('not_found', 'Unknown endpoint.')
  const [, slug, action, file, update, updateAction, updateFile] = route
  const link = await lookup(env, slug)
  if (!link) fail('not_found', 'Unknown link.')
  if (link.device_id !== id) fail('forbidden', 'Owner required.')
  if (link.expires_at <= Date.now() || ['deleted', 'expired'].includes(link.status))
    fail('gone', 'Link no longer available.')
  if (!action && method === 'GET') return Response.json(details(env, link))
  if (!action && method === 'DELETE') {
    await env.DB.batch([
      env.DB.prepare("UPDATE links SET status='deleted' WHERE slug=? AND status!='deleted'").bind(slug),
      audit(env, id, 'delete', slug),
    ])
    await removeObjects(env, link)
    return Response.json({ ok: true })
  }
  if (action === 'updates' && !update && method === 'POST') return createUpdate(req, env, link)
  if (update !== undefined) {
    if (!validUpdateId(update)) fail('not_found', 'Unknown update.')
    if (updateAction === 'finalize' && method === 'POST')
      return Response.json({
        ...details(env, await finalizeUpdate(env, link, update)),
        previous_expires_at: iso(link.expires_at),
        max_expires_at: iso(lifetimeEnd(env, link)),
      })
    if (updateFile !== undefined && method === 'PUT')
      return uploadUpdate(req, env, link, update, updateFile)
    fail('not_found', 'Unknown endpoint.')
  }
  if (link.status !== 'pending') fail('conflict', 'Link is immutable.')
  if (action === 'finalize' && method === 'POST') return finalize(env, link)
  if (file !== undefined && method === 'PUT') return upload(req, env, link, file)
  fail('not_found', 'Unknown endpoint.')
}
