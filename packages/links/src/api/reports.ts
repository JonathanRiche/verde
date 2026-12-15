import { limit, origin, type Env } from '../env'
import { validSlug, slugFromHost } from '../lib/slug'
import { ipHash } from '../lib/ip'
import { audit, invalidate, lookup } from '../lib/store'
import { fail, invalid, json, optionalText } from './errors'

export const reasons = ['phishing', 'malware', 'copyright', 'illegal', 'spam', 'other']

function reportedSlug(link: unknown, env: Env) {
  if (typeof link !== 'string') invalid()
  if (validSlug(link)) return link
  let url: URL
  try {
    url = new URL(link)
  } catch {
    invalid('Invalid link.')
  }
  const slug = slugFromHost(url.host, env.ROOT_DOMAIN)
  if (!slug || !['https:', 'http:'].includes(url.protocol)) invalid('Invalid link.')
  return slug
}

export async function report(req: Request, env: Env, ctx: ExecutionContext) {
  const form = req.headers.get('Content-Type')?.startsWith('application/x-www-form-urlencoded')
  const body = form
    ? Object.fromEntries(new URLSearchParams(new TextDecoder().decode(await req.arrayBuffer())))
    : await json(req)
  const slug = reportedSlug(body.link, env)
  const reason = body.reason
  if (typeof reason !== 'string' || !reasons.includes(reason)) invalid('Invalid reason.')
  const details = optionalText(body.details, 2000)
  const contact = optionalText(body.contact, 200)
  const link = await lookup(env, slug)
  if (!link || !link.activated_at || link.expires_at <= Date.now() || link.status === 'deleted')
    fail('not_found', 'Unknown link.')
  const db = env.DB
  const [added, , , disabled] = await db.batch([
    db
      .prepare(
        `INSERT OR IGNORE INTO reports(id,slug,reason,details,contact,reporter_ip_hash,created_at)
      VALUES(?,?,?,?,?,?,?)`,
      )
      .bind(crypto.randomUUID(), slug, reason, details, contact, await ipHash(req, env), Date.now()),
    audit(env, 'system:reports', 'report', slug, reason),
    db.prepare('UPDATE links SET report_count=report_count+1 WHERE slug=? AND changes()>0').bind(slug),
    db
      .prepare(
        `UPDATE links SET status='disabled',status_reason='auto:reports'
      WHERE slug=? AND status='active' AND report_count>=? AND changes()>0`,
      )
      .bind(slug, limit(env, 'REPORT_AUTO_DISABLE_THRESHOLD')),
    audit(env, 'system:reports', 'disable', slug, 'auto:reports'),
  ])
  if (disabled.meta.changes) await invalidate(env, slug)
  if (added.meta.changes && env.REPORT_WEBHOOK_URL) {
    const message = `Verde Links report · ${slug} · ${reason}`
    ctx.waitUntil(
      fetch(env.REPORT_WEBHOOK_URL, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ text: message, content: message, message }),
      })
        .then((r) => r.body?.cancel())
        .catch(() => console.warn('Report notification failed')),
    )
  }
  return form
    ? Response.redirect(origin(env) + '/report?thanks=1', 303)
    : Response.json({ ok: true }, { status: 202 })
}
