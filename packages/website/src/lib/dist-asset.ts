import { join, sep } from 'node:path'

/** File below `clientDir/assets` for a request path, or undefined if the path leaves that folder. */
export function distAssetPath(clientDir: string, pathname: string): string | undefined {
  const file = join(clientDir, pathname)
  return file.startsWith(join(clientDir, 'assets') + sep) ? file : undefined
}
