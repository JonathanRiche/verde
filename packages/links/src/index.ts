import { origin, type Env } from './env'
import { admin } from './api/admin'
import { links, publicManifest } from './api/links'
import { report } from './api/reports'
import { fail } from './api/errors'
import { slugFromHost } from './lib/slug'
import { wellKnown } from './lib/app_links'
import { apex, errorPage } from './pages'
import { serve } from './serve/site'
import { cleanup } from './cron'

async function route(req: Request, env: Env, ctx: ExecutionContext) {
  const url = new URL(req.url)
  const root = env.ROOT_DOMAIN
  if (url.host === 'www.' + root)
    return Response.redirect(origin(env) + url.pathname + url.search, 301)
  const read = req.method === 'GET' || req.method === 'HEAD'
  if (url.host !== root) {
    const slug = slugFromHost(url.host, root)
    return slug && read ? serve(env, slug, url, req.headers.get('If-None-Match')) : errorPage(env, 404)
  }
  const known = read ? wellKnown(url.pathname) : null
  if (known) return known
  if (!url.pathname.startsWith('/api/v1/'))
    return read ? apex(env, url, req.headers.get('User-Agent') ?? '') : errorPage(env, 404)
  const path = url.pathname.slice('/api/v1'.length)
  if (path === '/health' && read) return Response.json({ ok: true })
  if (path === '/reports' && req.method === 'POST') return report(req, env, ctx)
  if (path.startsWith('/admin/')) return admin(req, env, path)
  const manifest = /^\/links\/([^/]+)\/manifest$/.exec(path)
  if (manifest && read) return publicManifest(env, manifest[1])
  if (path === '/links' || path.startsWith('/links/')) return links(req, env, path)
  fail('not_found', 'Unknown endpoint.')
}

export default {
  async fetch(req: Request, env: Env, ctx: ExecutionContext) {
    try {
      return await route(req, env, ctx)
    } catch (error) {
      if (error instanceof Response) return error
      console.error('Verde Links request failed', error instanceof Error ? error.name : 'Unknown')
      return Response.json(
        { error: { code: 'internal', message: 'Internal server error.' } },
        { status: 500 },
      )
    }
  },
  scheduled(event: ScheduledController, env: Env) {
    return cleanup(env, event.scheduledTime)
  },
} satisfies ExportedHandler<Env>
