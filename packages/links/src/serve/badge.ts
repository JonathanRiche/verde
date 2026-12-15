import { reportUrl, type Env, type Link } from '../env'
import { escape } from '../pages'
import { remaining } from '../lib/time'

export function badge(response: Response, env: Env, link: Link) {
  const title = link.title ? escape(link.title) + ' · ' : ''
  const markup = `<verde-badge style="all:initial"><template shadowrootmode="closed">
    <aside style="all:initial;position:fixed;right:12px;bottom:12px;z-index:2147483647;background:#141a1d;color:#eaf0f2;border:1px solid #2a3338;border-radius:12px;padding:9px 14px;font:13px system-ui;max-width:80vw;overflow-wrap:anywhere">
    ${title}Shared with Verde · expires in ${remaining(link.expires_at)} · <a style="color:#50c878" href="${escape(reportUrl(env, link.slug))}" target="_blank" rel="noopener">Report</a>
    </aside></template></verde-badge>`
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
