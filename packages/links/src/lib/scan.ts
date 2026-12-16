import type { Env, Link } from '../env'
import { fail } from '../api/errors'

export async function scan(env: Env, link: Link) {
  const files = await env.DB.prepare(
    `SELECT path FROM files WHERE slug=? AND content_type='text/html' ORDER BY path=? DESC,path`,
  )
    .bind(link.slug, link.primary_path)
    .all<{ path: string }>()
  await scanPages(env, link.storage_prefix, files.results.map((f) => f.path))
}

/** Refuses password fields in the given HTML pages, stored under prefix. */
export async function scanPages(env: Env, prefix: string, paths: string[]) {
  for (const path of paths) {
    const obj = await env.BUCKET.get(prefix + path)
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
