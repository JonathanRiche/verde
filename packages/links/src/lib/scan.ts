import type { Env, Link } from '../env'
import { fail } from '../api/errors'

export async function scan(env: Env, link: Link) {
  const files = await env.DB.prepare(
    `SELECT path FROM files WHERE slug=? AND content_type='text/html' ORDER BY path=? DESC,path`,
  )
    .bind(link.slug, link.primary_path)
    .all<{ path: string }>()
  for (const { path } of files.results) {
    const obj = await env.BUCKET.get(link.storage_prefix + path)
    if (!obj) fail('conflict', 'Missing upload.')
    let rejected = false
    const scan = new HTMLRewriter().on('input', {
      element(el) {
        if (
          el.getAttribute('type')?.trim().toLowerCase() === 'password' ||
          el.getAttribute('autocomplete')?.toLowerCase().split(/\s+/).includes('current-password')
        )
          rejected = true
      },
    })
    await scan.transform(new Response(obj.body)).arrayBuffer()
    if (rejected) fail('content_policy', "Password fields aren't allowed on free links")
  }
}
