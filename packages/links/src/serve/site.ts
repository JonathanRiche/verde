import { origin, type Link, type Env, type Asset } from '../env'
import { archive } from '../lib/mime'
import { decodePath, encodePath, validPath } from '../lib/paths'
import { linkVersion, publicLink } from '../lib/store'
import { remaining } from '../lib/time'
import { errorPage } from '../pages'
import { headers } from './headers'
import { badge } from './badge'
import { listing } from './listing'
import { viewer } from './file_viewer'

// The prefix is read with the file row, so both always name the same version of an updated link.
type Stored = Asset & { prefix: string }

async function raw(
  env: Env,
  link: Link,
  file: Stored,
  status: number,
  download: boolean,
  ifNoneMatch: string | null,
) {
  const h = headers(link, file.content_type, download ? 'download' : 'raw')
  // Content is revalidated on every use (no-cache), so an update shows on the next load.
  const version = linkVersion({ storage_prefix: file.prefix })
  const badged = !download && link.kind === 'site' && file.content_type === 'text/html'
  // The badge shows the remaining lifetime, so badged pages change as that text does.
  // Weak, so the edge keeps it on HTML it may rewrite (it drops strong tags there).
  const etag = `W/"${file.sha256.slice(0, 32)}-v${version}-${link.kind}-${link.plan}-${link.hide_badge}${
    badged ? '-' + remaining(link.expires_at) : ''
  }"`
  h.set('ETag', etag)
  if (status === 200 && ifNoneMatch?.split(/\s*,\s*/).includes(etag))
    return new Response(null, { status: 304, headers: h })
  const obj = await env.BUCKET.get(file.prefix + file.path)
  if (!obj) return errorPage(env, 404, link.slug)
  if (download || archive(file.path)) {
    const name = encodeURIComponent(file.path.split('/').pop()!).replace(
      /['()*]/g,
      (c) => '%' + c.charCodeAt(0).toString(16),
    )
    h.set('Content-Disposition', `attachment; filename*=UTF-8''${name}`)
  }
  const response = new Response(obj.body, { status, headers: h })
  if (!badged) return response
  // The runtime drops the ETag of rewritten bodies; this one already covers the badge.
  const rewritten = badge(response, env, link)
  const result = new Response(rewritten.body, rewritten)
  result.headers.set('ETag', etag)
  return result
}

export async function serve(env: Env, slug: string, url: URL, ifNoneMatch: string | null = null) {
  const link = await publicLink(env, slug)
  if (typeof link === 'number') return errorPage(env, link, slug)
  const download = url.searchParams.get('download') === '1'
  const path = decodePath(url.pathname.slice(1))
  if (path === null || (path && !validPath(path.replace(/\/$/, ''))))
    return errorPage(env, 404, slug)
  const find = (name: string) =>
    env.DB.prepare(
      `SELECT files.*,links.storage_prefix AS prefix FROM files JOIN links ON links.slug=files.slug
      WHERE files.slug=? AND files.path=?`,
    )
      .bind(slug, name)
      .first<Stored>()
  if (link.kind === 'file') {
    if (path && path !== link.primary_path) return errorPage(env, 404, slug)
    const file = await find(link.primary_path!)
    if (!file) return errorPage(env, 404, slug)
    return path ? raw(env, link, file, 200, download, ifNoneMatch) : viewer(env, link, file)
  }
  const directory = !path || path.endsWith('/')
  const prefix = directory ? path : path + '/'
  const file = directory
    ? await find(path ? prefix + 'index.html' : (link.primary_path ?? 'index.html'))
    : ((await find(path)) ?? (await find(path + '.html')))
  if (file) return raw(env, link, file, 200, !directory && download, ifNoneMatch)
  const children = await env.DB.prepare(
    'SELECT path FROM files WHERE slug=? AND substr(path,1,length(?2))=?2',
  )
    .bind(slug, prefix)
    .all<{ path: string }>()
  if (children.results.length) {
    if (!directory) {
      const h = headers(link)
      h.set('Location', origin(env, slug) + '/' + encodePath(prefix) + url.search)
      return new Response(null, { status: 301, headers: h })
    }
    return listing(
      env,
      link,
      prefix,
      children.results.map((r) => r.path),
    )
  }
  const fallback = await find('404.html')
  return fallback ? raw(env, link, fallback, 404, false, null) : errorPage(env, 404, slug)
}
