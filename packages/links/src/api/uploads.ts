import { limit, type Env, type Asset, type Link } from '../env'
import { decodePath } from '../lib/paths'
import { fail, invalid } from './errors'

export async function upload(req: Request, env: Env, link: Link, raw: string) {
  const path = decodePath(raw)
  if (!path) invalid('Invalid path.')
  const file = await env.DB.prepare('SELECT * FROM files WHERE slug=? AND path=?')
    .bind(link.slug, path)
    .first<Asset>()
  if (!file) invalid('Undeclared path.')
  if (req.headers.get('Content-Length') !== String(file.size)) invalid('Incorrect Content-Length.')
  if (file.size > limit(env, 'MAX_FILE_BYTES')) fail('too_large', 'File too large.')
  const key = link.storage_prefix + path
  try {
    await env.BUCKET.put(key, req.body ?? '', { sha256: file.sha256 })
  } catch (err) {
    if (/checksum|digest|sha-?256|10037/i.test(String(err))) invalid('Incorrect SHA-256.')
    throw err
  }
  const result = await env.DB.prepare(
    `UPDATE files SET uploaded_at=? WHERE slug=? AND path=?
    AND EXISTS(SELECT 1 FROM links WHERE slug=files.slug AND status='pending')`,
  )
    .bind(Date.now(), link.slug, path)
    .run()
  if (!result.meta.changes) {
    // A concurrent delete may already have finished listing this prefix.
    const status = await env.DB.prepare('SELECT status FROM links WHERE slug=?')
      .bind(link.slug)
      .first('status')
    if (!status || status === 'expired' || status === 'deleted') await env.BUCKET.delete(key)
    fail('conflict', 'Link no longer pending.')
  }
  return Response.json({ path, size: file.size })
}
