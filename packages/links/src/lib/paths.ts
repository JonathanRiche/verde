import { utf8 } from './ip'

export function validPath(path: string) {
  return (
    path.length > 0 &&
    path.isWellFormed() &&
    path.normalize('NFC') === path &&
    utf8.encode(path).length <= 512 &&
    !/[\\\p{Cc}]/u.test(path) &&
    path.split('/').every((s) => s && (!s.startsWith('.') || s === '.well-known'))
  )
}

export const encodePath = (path: string) => path.split('/').map(encodeURIComponent).join('/')
export function decodePath(raw: string) {
  if (/%2f/i.test(raw)) return null
  try {
    // Clients send paths as the filesystem spells them (macOS may use NFD); store and match NFC.
    return decodeURIComponent(raw).normalize('NFC')
  } catch {
    return null
  }
}
