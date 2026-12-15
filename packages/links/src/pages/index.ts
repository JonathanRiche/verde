import { origin, reportUrl, type Env, type Link } from '../env'
import { headers } from '../serve/headers'
import { reasons } from '../api/reports'
import { escape } from '../lib/html'
import { logo } from '../lib/logo'
import { publicLink } from '../lib/store'
import { badgeMarkup } from '../serve/badge'
import { openContent, openStyle } from './open'

const style = `
*{box-sizing:border-box}body{color-scheme:dark;margin:0;background:#090c0d;color:#eaf0f2;font:16px/1.6 system-ui,-apple-system,sans-serif;overflow-wrap:anywhere}
main{max-width:960px;width:92%;margin:auto}header,footer,.row{display:flex;align-items:center;justify-content:space-between;gap:1rem;flex-wrap:wrap}
header,footer{padding:24px 0;font-size:14px}header{border-bottom:1px solid #2a3338}
main:has(+verde-badge) footer{padding-bottom:64px}
section{margin:6vh auto 0;padding:clamp(18px,4vw,42px);background:#141a1d;border:1px solid #2a3338;border-radius:18px}
h1{font-size:clamp(26px,4vw,44px);line-height:1.15;letter-spacing:-.035em;margin:.35em 0}
p,small,footer{color:#9ca8b0}a,strong{color:#50c878}a,button,select{cursor:pointer}a{text-underline-offset:4px}
:focus-visible{outline:3px solid #50c878;outline-offset:4px}.brand{display:inline-flex;align-items:center;gap:10px;font-size:20px;font-weight:700;text-decoration:none}.brand .logo{width:20px;height:24px;color:#50c878}
button,.button{display:inline-block;border:0;background:#50c878;color:#090c0d;border-radius:8px;font:inherit;font-weight:650;padding:10px 18px;text-decoration:none}
label{display:block;margin:1rem 0}input,textarea,select,pre{font:inherit;padding:12px;width:100%;color:inherit;background:#090c0d;border:1px solid #2a3338;border-radius:8px}
pre,code{font:14px/1.7 ui-monospace,monospace}pre{overflow:auto;counter-reset:num}pre span:before{counter-increment:num;content:counter(num);color:#9ca8b0;display:inline-block;text-align:right;min-width:3ch;margin-right:2ch;user-select:none}
img,video,audio,iframe{display:block;margin:24px auto;max-width:100%;max-height:65vh}iframe{width:100%;height:65vh;border:0}
li{list-style:none;padding:10px 0;border-bottom:1px solid #2a3338}ul{padding:0}`

export function page(
  env: Env,
  title: string,
  content: string,
  status = 200,
  slug = '',
  link?: Link,
) {
  const base = escape(origin(env))
  const body = `<header><a class="brand" href="${base}/">${logo()}Verde Links</a><a href="${escape(reportUrl(env, slug))}">Report</a></header>
    <section><h1>${escape(title)}</h1>${content}</section>`
  return render(env, title, body, { status, link })
}

function render(
  env: Env,
  title: string,
  body: string,
  { status = 200, link, extraStyle = '' }: { status?: number; link?: Link; extraStyle?: string },
) {
  const h = headers(link)
  if (!link)
    h.set(
      'Content-Security-Policy',
      "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
    )
  return new Response(
    `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>${escape(title)} · Verde Links</title><style>${style}${extraStyle}</style></head>
    <body><main>${body}
    <footer><a href="mailto:abuse@verdeai.link">abuse@verdeai.link</a><a href="${escape(origin(env))}/terms">Terms</a></footer>
    </main>${link ? badgeMarkup(env, link) : ''}</body></html>`,
    { status, headers: h },
  )
}

export function errorPage(env: Env, status: 404 | 410 | 451, slug = '') {
  const [title, description] = {
    404: ['Page not found', 'Check the address or ask the sender for a new link.'],
    410: ['This link has expired', 'Ask the sender to share a fresh copy.'],
    451: ['This link was removed', 'This content is unavailable following a report or review.'],
  }[status]
  return page(env, title, `<p>${description}</p><strong>${status}</strong>`, status, slug)
}

export async function apex(env: Env, url: URL, userAgent: string) {
  const open = /^\/open\/([^/]+)$/.exec(url.pathname)
  if (open) {
    const link = await publicLink(env, open[1])
    if (typeof link === 'number') return errorPage(env, link, open[1])
    const phone = /iPhone|iPad|Android/i.test(userAgent)
    return render(env, 'Open in Verde', openContent(env, link, phone), { extraStyle: openStyle })
  }
  if (url.pathname === '/')
    return page(
      env,
      'Share a snapshot for 24 hours.',
      `<p>Publish a static site, folder, or file from Verde. Anyone with the link can open it until it expires.</p>
    <pre>verde share ./dist</pre><p>Free links hold up to 50 MiB. Keep secrets and private files out of shared folders.</p>
    <a href="/report">Report abuse</a>`,
    )
  if (url.pathname === '/terms')
    return page(
      env,
      'Terms of use',
      `<p>Share only material you have permission to publish. Do not upload malware, phishing pages, spam, or illegal content.</p>
    <p>Free links are public for up to 24 hours. We may remove content or block abusive devices. We keep device identifiers and hashed network addresses to enforce limits and investigate reports.</p>
    <a href="/report">Report a link</a>`,
    )
  if (url.pathname === '/report') {
    if (url.searchParams.has('thanks'))
      return page(env, 'Thank you', '<p>Your report has been received.</p>')
    return page(
      env,
      'Report a link',
      `<form method="post" action="/api/v1/reports">
      <label>Link or slug<input required name="link" value="${escape(url.searchParams.get('link') ?? '')}"></label>
      <label>Reason<select name="reason">${reasons.map((r) => `<option>${r}</option>`).join('')}</select></label>
      <label>Details<textarea name="details" maxlength="2000" rows="5"></textarea></label>
      <label>Contact (optional)<input name="contact" maxlength="200"></label>
      <button>Send report</button></form>`,
    )
  }
  return errorPage(env, 404)
}
