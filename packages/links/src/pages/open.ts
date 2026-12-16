import { origin, reportUrl, type Env, type Link } from '../env'
import { escape } from '../lib/html'
import { logo } from '../lib/logo'
import { remaining } from '../lib/time'
import { androidPackage, playStoreUrl } from '../lib/app_links'

const downloads = {
  macOS: 'https://openverde.ai/#install',
  Linux: 'https://openverde.ai/#install',
  Windows: 'https://openverde.ai/#install',
  iPhone: 'https://openverde.ai/#mobile',
  Android: 'https://openverde.ai/#mobile',
}

export const openStyle = `
main{max-width:548px;font:14px/1.5 Inter,system-ui,sans-serif}
article{display:flex;flex-direction:column;align-items:center;gap:14px;text-align:center;padding:40px 0}
.logo{display:inline-block;flex:none;width:16px;height:19px;color:#50c878}
article>.logo{width:34px;height:40px}
h1{font-size:22px;margin:0;letter-spacing:normal}
p{max-width:440px;margin:0;font-size:13.5px;line-height:1.55}
.card{width:100%;border:1px solid #2a3338;border-radius:12px;background:#141a1d;padding:14px 16px;text-align:left;display:flex;gap:12px;align-items:center}
.card bdi{font-weight:600}
.card small{display:block;font:12.5px/1.5 ui-monospace,monospace;margin-top:2px}
.button,.downloads a{display:inline-flex;align-items:center;justify-content:center;min-height:44px;padding:0 22px;font-size:14.5px;color:#06210f}
.downloads{display:flex;gap:8px;flex-wrap:wrap;justify-content:center}
.downloads a{min-height:30px;padding:0 14px;border-radius:8px;font-size:12px;font-weight:500;color:inherit;background:#1e2629;border:1px solid #2a3338;text-decoration:none}
.button:hover,.downloads a:hover{filter:brightness(1.2)}
hr{border:0;border-top:1px solid #2a3338;width:100%;margin:6px 0}
.note,code{font-size:12px;color:#91a0a9}
code{display:block;user-select:all;cursor:text}
footer{border-top:1px solid #2a3338;font-size:12px}
@media(max-width:479px){article{padding:24px 4px;gap:12px}h1{font-size:19px}.button{width:100%}}
`

function size(bytes: number) {
  if (bytes < 1024) return bytes + ' B'
  if (bytes < 1024 * 1024) return Math.ceil(bytes / 1024) + ' KB'
  return (bytes / (1024 * 1024)).toFixed(1) + ' MB'
}

export type Platform = 'android' | 'ios' | 'desktop'

export function platform(userAgent: string): Platform {
  if (/Android/i.test(userAgent)) return 'android'
  return /iPhone|iPad|iPod/i.test(userAgent) ? 'ios' : 'desktop'
}

// Android opens the app through an intent URL, or the Play listing when the installed app
// is missing or predates Verde Links. Elsewhere the verde:// scheme is the in-page route;
// taps from other pages and apps reach the phone apps as verified https links.
function appHref(slug: string, on: Platform) {
  const route = 'links/open?slug=' + encodeURIComponent(slug)
  if (on !== 'android') return 'verde://' + route
  const fallback = encodeURIComponent(playStoreUrl)
  return `intent://${route}#Intent;scheme=verde;package=${androidPackage};S.browser_fallback_url=${fallback};end`
}

const stores = {
  android: ['Get it on Google Play', playStoreUrl],
  ios: ['Get Verde for iPhone', downloads.iPhone],
} as const

export function openContent(env: Env, link: Link, on: Platform) {
  const phone = on !== 'desktop'
  const host = new URL(origin(env, link.slug)).host
  const title = link.title || link.primary_path || 'Shared files'
  const count = link.file_count + (link.file_count === 1 ? ' file' : ' files')
  const href = appHref(link.slug, on)
  const store = on === 'desktop' ? '' : stores[on]
  const buttons = Object.entries(downloads)
    .map(([name, url]) => `<a href="${escape(url)}">${escape(name)}</a>`)
    .join('')
  return `<article>
    ${logo()}
    <h1>${phone ? 'Open in Verde' : 'Open this link in Verde'}</h1>
    <p>${
      phone
        ? 'When you open this link, the app sends it to your paired computer. Verde copies the files into a new folder and starts a chat you can follow on your phone.'
        : 'Verde downloads a copy of the files into a new folder and starts a chat so you can edit them with an agent.'
    }</p>
    <div class="card">${logo()}<div><bdi>${escape(title)}</bdi>
      <small>${escape(host)} · ${escape(link.kind)} · ${count} · ${size(link.total_bytes)} · expires in ${remaining(link.expires_at)}</small>
    </div></div>
    <a class="button" href="${escape(href)}">${phone ? 'Open in the Verde app' : 'Open in Verde'}</a>
    ${store ? `<p class="note">No Verde app yet? <a href="${escape(store[1])}">${store[0]}</a></p>` : ''}
    <p class="note">Nothing runs automatically. Review the files before running them.</p>
    <hr>
    <p>Don't have Verde yet?</p>
    <div class="downloads">${buttons}</div>
    <div><code>curl -fsSL https://openverde.ai/install.sh | sh</code>
    <code>irm https://openverde.ai/install.ps1 | iex</code></div>
    <a href="${escape(reportUrl(env, link.slug))}">Report this link</a>
  </article>`
}
