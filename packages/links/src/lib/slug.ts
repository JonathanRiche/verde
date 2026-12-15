const alphabet = 'abcdefghijkmnpqrstuvwxyz23456789'
// All reserved labels are shorter than ten characters.
export const validSlug = (slug: string) => /^[abcdefghijkmnpqrstuvwxyz23456789]{10}$/.test(slug)
export const newSlug = () =>
  Array.from(crypto.getRandomValues(new Uint8Array(10)), (b) => alphabet[b % 32]).join('')

export function slugFromHost(host: string, root: string) {
  if (!host.endsWith('.' + root)) return ''
  const slug = host.slice(0, -root.length - 1)
  return validSlug(slug) ? slug : ''
}
