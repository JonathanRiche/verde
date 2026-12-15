import type { Env } from '../env'

export const utf8 = new TextEncoder()
export const hex = (bytes: ArrayBuffer) =>
  Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, '0')).join('')

function normalize(ip: string) {
  if (!ip.includes(':')) return ip
  // URL canonicalizes compressed and mixed IPv6 before we take the /64.
  const [left, right] = new URL('http://[' + ip + ']').hostname.slice(1, -1).split('::')
  const head = left ? left.split(':') : []
  const tail = right ? right.split(':') : []
  return (
    [...head, ...Array(8 - head.length - tail.length).fill('0'), ...tail].slice(0, 4).join(':') + '::'
  )
}

export async function ipHash(req: Request, env: Env) {
  if (!env.IP_HASH_SALT) throw new Error('Missing IP_HASH_SALT')
  const ip = normalize(req.headers.get('CF-Connecting-IP') ?? '127.0.0.1')
  const key = await crypto.subtle.importKey(
    'raw',
    utf8.encode(env.IP_HASH_SALT),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  )
  return hex(await crypto.subtle.sign('HMAC', key, utf8.encode(ip))).slice(0, 32)
}
