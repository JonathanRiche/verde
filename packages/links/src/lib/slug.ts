import { MAX_NAME } from './names'

const alphabet = 'abcdefghijkmnpqrstuvwxyz23456789'
const random = (n: number) =>
  Array.from(crypto.getRandomValues(new Uint8Array(n)), (b) => alphabet[b % 32]).join('')

// Unnamed links: ten random characters. Named links: <name>-<eight random characters>, so a name can
// never equal a reserved label and the whole DNS label stays at most 49 characters.
const legacy = /^[abcdefghijkmnpqrstuvwxyz23456789]{10}$/
const named = /^[a-z0-9]+(?:-[a-z0-9]+)*-[abcdefghijkmnpqrstuvwxyz23456789]{8}$/
export const validSlug = (slug: string) =>
  legacy.test(slug) || (named.test(slug) && slug.length <= MAX_NAME + 9)

export const newSlug = (name = '') => (name ? `${name}-${random(8)}` : random(10))

export function slugFromHost(host: string, root: string) {
  if (!host.endsWith('.' + root)) return ''
  const slug = host.slice(0, -root.length - 1)
  return validSlug(slug) ? slug : ''
}
