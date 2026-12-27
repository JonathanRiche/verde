import { limit, type Env, type Link, type Asset } from '../env'
import { encodePath } from '../lib/paths'
import { iso } from '../lib/time'
import { escape } from '../lib/html'
import { page, errorPage } from '../pages'

export async function viewer(env: Env, link: Link, file: Asset & { prefix?: string }) {
  const url = '/' + escape(encodePath(file.path))
  const type = file.content_type
  let preview = ''
  if (type.startsWith('image/')) preview = `<img src="${url}" alt="${escape(file.path)}">`
  else if (type.startsWith('video/')) preview = `<video controls src="${url}"></video>`
  else if (type.startsWith('audio/')) preview = `<audio controls src="${url}"></audio>`
  else if (type === 'application/pdf') preview = `<iframe title="PDF preview" src="${url}"></iframe>`
  else if (
    (type.startsWith('text/') || ['application/json', 'application/xml'].includes(type)) &&
    file.size <= limit(env, 'TEXT_PREVIEW_BYTES')
  ) {
    const obj = await env.BUCKET.get((file.prefix ?? link.storage_prefix) + file.path)
    if (!obj) return errorPage(env, 404, link.slug)
    const lines = escape(await obj.text()).split('\n')
    preview = `<pre tabindex="0">${lines.map((line) => '<span>' + line + '</span>').join('\n')}</pre>`
  }
  return page(
    env,
    link.title || file.path,
    `
    <div class="row"><p>${escape(file.path)} · ${file.size.toLocaleString('en-US')} bytes · ${escape(type)}</p>
    <a class="button" href="${url}?download=1" download>Download</a></div>${preview}
    <small>Expires ${iso(link.expires_at)}<br>SHA-256 <code>${escape(file.sha256)}</code></small>`,
    200,
    link.slug,
    link,
  )
}
