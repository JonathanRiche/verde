import { limit, type Env, type Asset } from '../env'
import { fail, invalid, optionalText } from '../api/errors'
import { validPath } from './paths'
import { mime } from './mime'
import { day } from './time'
import { automaticName, explicitName } from './names'

/**
 * The link name: an explicit `name` must pass the policy; otherwise one is derived from `name_hint`.
 * Clients opt in by sending either field. Never derive a name from `title` alone: clients released
 * before named links accept only ten-character slugs and reject anything else as an invalid response.
 */
function linkName(body: Record<string, unknown>) {
  const explicit = optionalText(body.name, 120)
  if (explicit !== null) {
    const result = explicitName(explicit)
    if ('problem' in result) fail('name_not_allowed', result.problem)
    return result.name
  }
  const hint = optionalText(body.name_hint, 200)
  return hint ? automaticName(hint) : ''
}

export function manifest(body: Record<string, unknown>, env: Env) {
  const { kind, files, ttl_seconds = limit(env, 'MAX_TTL_SECONDS') } = body
  if (
    (kind !== 'file' && kind !== 'site') ||
    !Array.isArray(files) ||
    !files.length ||
    (kind === 'file' && files.length !== 1)
  )
    invalid('Invalid kind or file count.')
  if (files.length > limit(env, 'MAX_FILES')) fail('too_large', 'Too many files.')
  if (typeof ttl_seconds !== 'number' || !Number.isSafeInteger(ttl_seconds) || ttl_seconds < 1)
    invalid('Invalid lifetime.')
  const ttl = Math.min(ttl_seconds, limit(env, 'MAX_TTL_SECONDS'))
  const title = optionalText(body.title, 120)
  const name = linkName(body)
  let total = 0
  const seen = new Set<string>()
  const assets: Asset[] = files.map((file) => {
    const { path: declared, size, sha256 } = file ?? {}
    if (typeof declared !== 'string' || !declared.isWellFormed()) invalid('Invalid path.')
    const path = declared.normalize('NFC')
    if (!validPath(path)) invalid('Invalid path.')
    const folded = path.toLowerCase().toUpperCase()
    if (seen.has(folded)) invalid('Duplicate path.')
    seen.add(folded)
    if (
      !Number.isSafeInteger(size) ||
      size < 0 ||
      typeof sha256 !== 'string' ||
      !/^[a-f0-9]{64}$/i.test(sha256)
    )
      invalid('Invalid size or SHA-256.')
    total += size
    if (size > limit(env, 'MAX_FILE_BYTES') || total > limit(env, 'MAX_LINK_BYTES'))
      fail('too_large', 'File or link too large.')
    return { path, size, sha256: sha256.toLowerCase(), content_type: mime(path) }
  })
  // Every HTML file is scanned at finalize, so oversized or excessive HTML is refused
  // up front instead of being skipped by the scan (padding must not bypass it).
  const pages = assets.filter((f) => f.content_type === 'text/html')
  if (pages.some((f) => f.size > limit(env, 'SCAN_BYTES')))
    fail('content_policy', `HTML files over ${limit(env, 'SCAN_BYTES') >> 20} MiB aren't allowed on free links.`)
  if (pages.length > limit(env, 'SCAN_FILES'))
    fail('content_policy', `Free links allow at most ${limit(env, 'SCAN_FILES')} HTML pages.`)
  const roots = assets.filter((f) => f.content_type === 'text/html' && !f.path.includes('/'))
  const primary =
    kind === 'file'
      ? assets[0].path
      : (roots.find((f) => f.path === 'index.html')?.path ?? (roots.length === 1 ? roots[0].path : null))
  return { kind, title, name, assets, total, primary, ttl }
}

// Only used after the conditional INSERT fails. Deleted links still consume quota.
export async function explainLimit(
  env: Env,
  id: string,
  ip: string,
  total: number,
  now: number,
): Promise<never> {
  const { results } = await env.DB.prepare(
    `SELECT device_id, created_ip_hash, created_at, total_bytes FROM links
    WHERE (device_id=? OR created_ip_hash=?) AND created_at>? ORDER BY created_at`,
  )
    .bind(id, ip, now - day)
    .all<{ device_id: string; created_ip_hash: string; created_at: number; total_bytes: number }>()
  const device = results.filter((r) => r.device_id === id)
  const network = results.filter((r) => r.created_ip_hash === ip)
  const retry = (at: number) => Math.max(1, Math.ceil((at + day - now) / 1000))
  if (device.length >= limit(env, 'DEVICE_LINKS'))
    fail('rate_limited', 'Daily link limit reached for this device.', retry(device[0].created_at))
  if (network.length >= limit(env, 'IP_LINKS'))
    fail('rate_limited', 'Daily link limit reached for this IP.', retry(network[0].created_at))
  for (const row of device.reverse()) {
    total += row.total_bytes
    if (total > limit(env, 'DEVICE_BYTES'))
      fail('quota_exceeded', 'Daily byte quota reached for this device.', retry(row.created_at))
  }
  fail('blocked', 'Device blocked.')
}
