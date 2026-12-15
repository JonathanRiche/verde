import { fail } from '../api/errors'

const blocked = new Set(
  'exe msi dll scr bat cmd com ps1 vbs jar apk dmg pkg app deb rpm iso img'.split(' '),
)
const types: Record<string, string> = {
  html: 'text/html',
  htm: 'text/html',
  css: 'text/css',
  js: 'text/javascript',
  mjs: 'text/javascript',
  json: 'application/json',
  map: 'application/json',
  webmanifest: 'application/manifest+json',
  wasm: 'application/wasm',
  xml: 'application/xml',
  md: 'text/markdown',
  csv: 'text/csv',
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  avif: 'image/avif',
  gif: 'image/gif',
  webp: 'image/webp',
  svg: 'image/svg+xml',
  ico: 'image/x-icon',
  bmp: 'image/bmp',
  mp4: 'video/mp4',
  webm: 'video/webm',
  mov: 'video/quicktime',
  ogv: 'video/ogg',
  mp3: 'audio/mpeg',
  ogg: 'audio/ogg',
  wav: 'audio/wav',
  m4a: 'audio/mp4',
  flac: 'audio/flac',
  pdf: 'application/pdf',
  woff: 'font/woff',
  woff2: 'font/woff2',
  ttf: 'font/ttf',
  otf: 'font/otf',
  zip: 'application/zip',
  rar: 'application/vnd.rar',
  '7z': 'application/x-7z-compressed',
}
const text = new Set(
  'txt log mdx markdown ts tsx jsx py rb rs go java c h cpp hpp sh zig sql yaml yml toml swift kt lua php vue scss'.split(
    ' ',
  ),
)

export function mime(path: string) {
  const ext = /\.([a-z0-9]+)$/i.exec(path)?.[1].toLowerCase() ?? ''
  if (blocked.has(ext)) fail('content_policy', 'File type not allowed on free links.')
  if (Object.hasOwn(types, ext)) return types[ext]
  return text.has(ext) ? 'text/plain' : 'application/octet-stream'
}
export const archive = (path: string) => /\.(zip|rar|7z)$/i.test(path)
