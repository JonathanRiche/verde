import { limit, type Env } from '../env'
import { hex, ipHash, utf8 } from '../lib/ip'
import { day } from '../lib/time'
import { fail } from './errors'

export async function adminAuth(req: Request, env: Env) {
  const digest = (s: string) => crypto.subtle.digest('SHA-256', utf8.encode(s))
  if (
    !env.ADMIN_TOKEN ||
    !crypto.subtle.timingSafeEqual(
      await digest(req.headers.get('Authorization') ?? ''),
      await digest('Bearer ' + env.ADMIN_TOKEN),
    )
  )
    fail('unauthorized', 'Admin token required.')
}

export async function authenticate(req: Request, env: Env) {
  const token = /^Bearer vld_([A-Za-z0-9_-]{43})$/.exec(req.headers.get('Authorization') ?? '')
  if (!token) fail('unauthorized', 'Device token required.')
  const secret = Uint8Array.from(atob(token[1].replaceAll('-', '+').replaceAll('_', '/') + '='), (c) =>
    c.charCodeAt(0),
  )
  const id = 'dev_' + hex(await crypto.subtle.digest('SHA-256', secret)).slice(0, 32)
  const ip = await ipHash(req, env)
  const now = Date.now()
  const db = env.DB
  // Keep registration and the rolling count in the same SQLite write.
  const [, seen] = await db.batch<{ status: string }>([
    db
      .prepare(
        `INSERT OR IGNORE INTO devices(id,created_at,created_ip_hash,last_seen_at)
      SELECT ?1,?2,?3,?2 WHERE NOT EXISTS(SELECT 1 FROM devices WHERE id=?1)
      AND (SELECT count(*) FROM devices WHERE created_ip_hash=?3 AND created_at>?)<?`,
      )
      .bind(id, now, ip, now - day, limit(env, 'IP_NEW_DEVICES')),
    db.prepare('UPDATE devices SET last_seen_at=? WHERE id=? RETURNING status').bind(now, id),
  ])
  if (!seen.results.length) {
    const oldest = await db
      .prepare('SELECT min(created_at) AS oldest FROM devices WHERE created_ip_hash=? AND created_at>?')
      .bind(ip, now - day)
      .first<number>('oldest')
    const retry = Math.max(1, Math.ceil(((oldest ?? now) + day - now) / 1000))
    fail('rate_limited', 'Daily new device limit reached for this IP.', retry)
  }
  if (seen.results[0].status === 'blocked') fail('blocked', 'Device blocked.')
  return { id, ip }
}
