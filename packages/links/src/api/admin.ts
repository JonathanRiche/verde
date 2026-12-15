import type { Env } from '../env'
import { audit, invalidate, lookup } from '../lib/store'
import { adminAuth } from './auth'
import { fail, invalid, json, optionalText } from './errors'

export async function admin(req: Request, env: Env, path: string) {
  await adminAuth(req, env)
  const db = env.DB
  if (req.method === 'GET' && path === '/admin/reports') {
    const status = new URL(req.url).searchParams.get('status') ?? 'open'
    if (!['open', 'actioned', 'dismissed'].includes(status)) invalid()
    const rows = await db
      .prepare('SELECT * FROM reports WHERE status=? ORDER BY created_at DESC')
      .bind(status)
      .all()
    return Response.json({ reports: rows.results })
  }
  const block = /^\/admin\/devices\/(dev_[a-f0-9]{32})\/block$/.exec(path)
  const route = /^\/admin\/links\/([^/]+)\/(disable|enable)$/.exec(path)
  if (req.method !== 'POST' || (!block && !route)) fail('not_found', 'Unknown endpoint.')
  if (block) {
    const id = block[1]
    const [device, , , links] = await db.batch<{ slug: string }>([
      db.prepare("UPDATE devices SET status='blocked',status_reason='admin:block' WHERE id=?").bind(id),
      audit(env, 'admin', 'block_device', id),
      db
        .prepare(
          `INSERT INTO audit_log(at,actor,action,target,detail)
        SELECT ?,'admin','disable',slug,'admin:block' FROM links WHERE device_id=? AND status IN ('active','pending')`,
        )
        .bind(Date.now(), id),
      db
        .prepare(
          `UPDATE links SET status='disabled',status_reason='admin:block'
        WHERE device_id=? AND status IN ('active','pending') RETURNING slug`,
        )
        .bind(id),
    ])
    if (!device.meta.changes) fail('not_found', 'Unknown device.')
    await Promise.all(links.results.map((r) => invalidate(env, String(r.slug))))
  } else if (route) {
    const [, slug, action] = route
    const link = await lookup(env, slug)
    if (!link) fail('not_found', 'Unknown link.')
    const disable = action === 'disable'
    const reason = disable ? optionalText((await json(req)).reason, 500) : null
    if (disable && !reason) invalid('Reason required.')
    const [result] = await db.batch<{ slug: string }>([
      db
        .prepare(
          `UPDATE links SET status=?,status_reason=? WHERE slug=? AND status IN ('active','disabled')
        AND activated_at IS NOT NULL AND expires_at>? AND device_id IN (SELECT id FROM devices WHERE status='active')`,
        )
        .bind(disable ? 'disabled' : 'active', disable ? 'admin:' + reason : null, slug, Date.now()),
      audit(env, 'admin', action, slug, reason),
      db
        .prepare("UPDATE reports SET status=? WHERE slug=? AND status='open' AND changes()>0")
        .bind(disable ? 'actioned' : 'dismissed', slug),
    ])
    if (!result.meta.changes) fail('conflict', 'Link unavailable.')
    await invalidate(env, slug)
  }
  return Response.json({ ok: true })
}
