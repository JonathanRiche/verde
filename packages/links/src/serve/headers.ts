import type { Link } from '../env'

const html =
  "form-action 'none'; connect-src 'self'; base-uri 'self'; object-src 'none'; frame-ancestors 'none'"
const sandbox =
  "sandbox; default-src 'none'; img-src 'self'; media-src 'self'; style-src 'unsafe-inline'"

export function headers(
  link?: Link,
  type = 'text/html',
  mode: 'page' | 'raw' | 'download' = 'page',
) {
  const age = link
    ? Math.max(0, Math.min(60, Math.floor((link.expires_at - Date.now()) / 1000)))
    : 0
  const result = new Headers({
    'Content-Type': type + (type.startsWith('text/') ? '; charset=utf-8' : ''),
    'X-Content-Type-Options': 'nosniff',
    'X-Robots-Tag': 'noindex, nofollow',
    'Referrer-Policy': 'strict-origin-when-cross-origin',
    'Permissions-Policy':
      'camera=(), microphone=(), geolocation=(), payment=(), usb=(), serial=(), hid=()',
    'Cache-Control': link ? 'public, max-age=' + age : 'no-store',
  })
  if (mode === 'download') result.set('Content-Security-Policy', sandbox)
  else if (mode === 'raw' && link?.kind === 'file')
    result.set(
      'Content-Security-Policy',
      type === 'application/pdf' ? "frame-ancestors 'self'" : sandbox,
    )
  // Every other user-content response gets the free-tier policy, not just text/html:
  // SVG and XML documents opened directly run script and can host forms too.
  else result.set('Content-Security-Policy', html)
  return result
}
