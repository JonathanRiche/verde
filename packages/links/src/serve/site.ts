import { origin, type Link, type Env, type Asset } from '../env'
import { archive } from '../lib/mime'
import { decodePath, encodePath, validPath } from '../lib/paths'
import { publicLink } from '../lib/store'
import { errorPage } from '../pages'
import { headers } from './headers'
import { badge } from './badge'
import { listing } from './listing'
import { viewer } from './file_viewer'

async function raw(env: Env, link: Link, file: Asset, status: number, download: boolean) {
  const obj = await env.BUCKET.get(link.storage_prefix + file.path)
  if (!obj) return errorPage(env, 404, link.slug)
  const h = headers(link, file.content_type, download ? 'download' : 'raw')
  if (download || archive(file.path)) {
    const name = encodeURIComponent(file.path.split('/').pop()!).replace(
      /['()*]/g,
      (c) => '%' + c.charCodeAt(0).toString(16),
    )
    h.set('Content-Disposition', `attachment; filename*=UTF-8''${name}`)
  }
  const response = new Response(obj.body, { status, headers: h })
  return !download && link.kind === 'site' && file.content_type === 'text/html'
    ? badge(response, env, link)
    : response
}

export async function serve(env: Env, slug: string, url: URL) {
  const link = await publicLink(env, slug)
  if (typeof link === 'number') return errorPage(env, link, slug)
  const download = url.searchParams.get('download') === '1'
  const path = decodePath(url.pathname.slice(1))
  if (path === null || (path && !validPath(path.replace(/\/$/, ''))))
    return errorPage(env, 404, slug)
  const find = (name: string) =>
    env.DB.prepare('SELECT * FROM files WHERE slug=? AND path=?').bind(slug, name).first<Asset>()
  if (link.kind === 'file') {
    if (path && path !== link.primary_path) return errorPage(env, 404, slug)
    const file = await find(link.primary_path!)
    if (!file) return errorPage(env, 404, slug)
    return path ? raw(env, link, file, 200, download) : viewer(env, link, file)
  }
  const directory = !path || path.endsWith('/')
  const prefix = directory ? path : path + '/'
  const file = directory
    ? await find(path ? prefix + 'index.html' : (link.primary_path ?? 'index.html'))
    : ((await find(path)) ?? (await find(path + '.html')))
  if (file) return raw(env, link, file, 200, !directory && download)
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
  return fallback ? raw(env, link, fallback, 404, false) : errorPage(env, 404, slug)
}
