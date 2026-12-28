import { expect, test } from 'bun:test'
import { join } from 'node:path'

import { distAssetPath } from './dist-asset'

const client = join('/site', 'dist', 'client')

test('a request path cannot leave the built assets folder', () => {
  expect(distAssetPath(client, '/assets/main-abc.js')).toBe(join(client, 'assets', 'main-abc.js'))
  expect(distAssetPath(client, '/assets/fonts/a.woff2')).toBe(join(client, 'assets', 'fonts', 'a.woff2'))
  for (const path of [
    '/assets/../../../vite.config.js',
    '/assets/../index.css',
    '/assets/../assets-old/main.js',
    '/assets/fonts/../../../secret.svg',
  ]) expect(distAssetPath(client, path)).toBeUndefined()
})
