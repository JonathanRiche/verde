import { origin, reportUrl, type Env, type Link } from '../env'
import { escape } from '../lib/html'
import { logo } from '../lib/logo'
import { remaining } from '../lib/time'

const style = `
:host{all:initial!important;direction:ltr!important;position:fixed!important;right:14px!important;bottom:14px!important;z-index:2147483647!important}
aside{display:flex;align-items:center;gap:2px;padding:4px;border-radius:999px;font:500 12.5px/1.35 Inter,system-ui,sans-serif;white-space:nowrap;box-shadow:0 6px 24px rgba(0,0,0,.18);background:rgba(255,255,255,.96);border:1px solid #dfe3ea;color:#2a3140;--green:#1f8f4e;--ink:white}
@media (prefers-color-scheme: dark){
  aside{background:rgba(20,26,29,.96);border-color:#2a3338;color:#dfe6ea;--green:#50c878;--ink:#06210f}
}
a,label{color:inherit;text-decoration:none;cursor:pointer;border-radius:999px}
.brand{display:flex;align-items:center;gap:7px;padding:5px 10px 5px 8px}
.logo{display:inline-block;flex:none;width:13px;height:15px;color:var(--green)}
.open{padding:6px 12px;font-weight:650;background:var(--green);color:var(--ink)}
.report{padding:5px 9px;opacity:.8}
input{position:absolute;width:1px;height:1px;opacity:0;pointer-events:none}
label{display:grid;place-items:center;width:24px;height:24px;font-size:14px}
label span{opacity:.65}
a:hover,label:hover{box-shadow:inset 0 0 0 1px currentColor}
a:focus-visible,input:focus-visible+label{outline:2px solid currentColor;outline-offset:1px}
.short,label .logo,aside:has(input:checked) a,input:checked+label span{display:none}
input:checked+label .logo{display:block;width:16px;height:19px}
@media (max-width:479px){.long{display:none}.short{display:inline}}
`

export function badgeMarkup(env: Env, link: Link) {
  const title = 'expires in ' + remaining(link.expires_at) + (link.title ? ' · ' + link.title : '')
  const target = 'target="_top" rel="noopener"'
  const report = `<a class="report" href="${escape(reportUrl(env, link.slug))}" ${target}>Report</a>`
  const minimal = link.plan !== 'free' && link.hide_badge
  const open = origin(env) + '/open/' + encodeURIComponent(link.slug)
  const content = minimal
    ? report
    : `
    <a class="brand" href="https://openverde.ai/?ref=verde-links" ${target} aria-label="Shared with Verde">
      ${logo()}<span class="long">Shared with Verde</span><span class="short">Verde</span>
    </a>
    <a class="open" href="${escape(open)}" ${target} aria-label="Open in Verde">
      <span class="long">Open in Verde ↗</span><span class="short">Open ↗</span>
    </a>
    ${report}
    <input type="checkbox" id="collapse" aria-label="Collapse Verde badge">
    <label for="collapse"><span>×</span>${logo()}</label>`
  return `<verde-badge><template shadowrootmode="closed"><style>${style}</style>
    <aside title="${escape(title)}">${content}</aside></template></verde-badge>`
}

export function badge(response: Response, env: Env, link: Link) {
  const markup = badgeMarkup(env, link)
  let inserted = false
  return new HTMLRewriter()
    .on('body', {
      element(el) {
        el.onEndTag((tag) => {
          tag.before(markup, { html: true })
          inserted = true
        })
      },
    })
    .onDocument({
      end(doc) {
        if (!inserted) doc.append(markup, { html: true })
      },
    })
    .transform(response)
}
