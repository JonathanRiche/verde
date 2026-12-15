import { limit, type Env, type Link } from './env'
import { day } from './lib/time'
import { audit, removeObjects } from './lib/store'

export async function cleanup(env: Env, now: number) {
  const db = env.DB
  const cutoff = now - limit(env, 'PENDING_TTL_SECONDS') * 1000
  // Keep terminal rows for quota and retry interrupted R2 cleanups while file rows remain.
  const due = await db
    .prepare(
      `SELECT * FROM links WHERE
    (status IN ('active','pending','disabled') AND expires_at<=?1)
    OR (status='pending' AND created_at<=?2)
    OR (status IN ('deleted','expired') AND EXISTS (SELECT 1 FROM files WHERE files.slug=links.slug))`,
    )
    .bind(now, cutoff)
    .all<Link>()
  for (const link of due.results) {
    if (link.status !== 'expired' && link.status !== 'deleted') {
      const stale = link.expires_at > now
      const [updated] = await db.batch([
        db
          .prepare(`UPDATE links SET status=? WHERE slug=? AND status=?`)
          .bind(stale ? 'deleted' : 'expired', link.slug, link.status),
        audit(env, 'system:cron', stale ? 'delete' : 'expire', link.slug),
      ])
      if (!updated.meta.changes) continue
    }
    await removeObjects(env, link)
  }
  await db.batch([
    db
      .prepare('DELETE FROM reports WHERE slug IN (SELECT slug FROM links WHERE expires_at<=?)')
      .bind(now - 30 * day),
    db
      .prepare("DELETE FROM links WHERE expires_at<=? AND status IN ('expired','deleted')")
      .bind(now - 30 * day),
  ])
}
