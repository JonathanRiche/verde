import type { Env, Link } from '../env'
import { encodePath } from '../lib/paths'
import { escape } from '../lib/html'
import { page } from '../pages'

export function listing(env: Env, link: Link, prefix: string, paths: string[]) {
  const entries = new Set(paths.map((path) => path.slice(prefix.length).replace(/\/.*$/, '/')))
  const rows = [...entries]
    .sort()
    .map((name) => `<li><a href="/${escape(encodePath(prefix + name))}">${escape(name)}</a></li>`)
  return page(
    env,
    link.title || 'Shared files',
    `<p>/${escape(prefix)}</p><ul>${rows.join('')}</ul>`,
    200,
    link.slug,
    link,
  )
}
