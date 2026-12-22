import { afterAll, afterEach, describe, expect, test } from 'bun:test'
import createDOMPurify from 'dompurify'
import { JSDOM } from 'jsdom'

import { filePathFromHref } from './citations.ts'
import { loadFilePreview, mediaKind } from './file_preview.ts'
import { renderMarkdownWith } from './markdown.ts'
import { attachedVideo, durationLabel, loadThumbnail, mediaPathsFromHtml, ThumbnailCache, tileWidth } from './media_preview.ts'

const ORIGIN = 'https://verde.example'
const dom = new JSDOM('', { url: ORIGIN })
const sanitizer = createDOMPurify(dom.window)
const original_fetch = globalThis.fetch
afterEach(() => { globalThis.fetch = original_fetch })
afterAll(() => dom.window.close())

const render = (body) => renderMarkdownWith(sanitizer, body, { fileCitations: true })
const paths = (body) => mediaPathsFromHtml(render(body), ORIGIN, (html) => new JSDOM(html).window.document)

describe('media paths in a message', () => {
  test('collects links, citations and backticked paths once, in order', () => {
    expect(paths('See `/w/a b.png` and `/w/shot.png`, [demo](/w/demo.mp4), `/w/shot.png`\n\n- `/w/clip.MOV`\n\n' +
      ':codex-file-citation{path="/w/out.webm" purpose="output"} [doc](/w/report.pdf)'))
      .toEqual(['/w/shot.png', '/w/demo.mp4', '/w/clip.MOV', '/w/out.webm'])
  })

  test('ignores fenced code, URLs, app routes, SVG and commands', () => {
    expect(paths('```\n/w/a.png\n```\n`/api/a.png` `//host/a.png` `https://x.io/a.png` `/w/a.svg` `cp /w/a.png /b.png` `rel/a.png`')).toEqual([])
    expect(paths('[remote](https://x.io/a.mp4)')).toEqual([])
  })

  test('caps previews per message', () => {
    expect(paths(Array.from({ length: 20 }, (_, i) => `\`/w/${i}.png\``).join(' '))).toHaveLength(12)
  })

  test('a backticked path becomes one viewer link; code inside a link keeps its target', () => {
    const html = render('`/w/x_y&z.mp4` [`/w/a.png`](/w/b.png)')
    const anchors = [...new JSDOM(html).window.document.querySelectorAll('a')]
    expect(anchors.map((a) => filePathFromHref(a.getAttribute('href'), ORIGIN))).toEqual(['/w/x_y&z.mp4', '/w/b.png'])
    expect(anchors[0].textContent).toBe('/w/x_y&z.mp4')
    // Outside transcripts (file viewer) code stays plain.
    expect(renderMarkdownWith(sanitizer, '`/w/a.png`')).not.toContain('<a')
  })
})

describe('video preview', () => {
  test('kinds', () => {
    expect(['/a.MP4', '/a.m4v', '/a.mov', '/a.webm', '/a.jpg', '/a.svg', '/a.mp3'].map(mediaKind))
      .toEqual(['video', 'video', 'video', 'video', 'image', null, null])
  })

  test('streams by URL after a HEAD and never downloads the body', async () => {
    const methods = []
    globalThis.fetch = async (_input, init) => { methods.push(init?.method ?? 'GET'); return new Response(null, { status: 200 }) }
    expect(await loadFilePreview('/w/a.mp4')).toEqual({ kind: 'video', url: '/api/file?path=%2Fw%2Fa.mp4' })
    expect(methods).toEqual(['HEAD'])
    globalThis.fetch = async () => new Response(null, { status: 404 })
    expect(await loadFilePreview('/w/a.mp4')).toEqual({ kind: 'none', reason: 'file not found' })
  })

  test('duration labels', () => {
    expect([0, 5.4, 65, 3725].map(durationLabel)).toEqual(['0:00', '0:05', '1:05', '1:02:05'])
  })
})

test('thumbnail cache evicts the least recently used and releases it', () => {
  const released = []
  const cache = new ThumbnailCache(100, (url) => released.push(url))
  cache.put('a', { state: 'ready', url: 'a' }, 50)
  cache.put('b', { state: 'ready', url: 'b' }, 50)
  cache.put('gone', { state: 'missing' }, 0, 1000)
  cache.get('a')
  cache.put('c', { state: 'ready', url: 'c' }, 50)
  expect(released).toEqual(['b'])
  expect(cache.get('a')?.state).toBe('ready')
  expect(cache.get('gone', 61_000)).toEqual({ state: 'missing' })
  expect(cache.get('gone', 61_001)).toBeUndefined()
})

test('tile width follows the aspect ratio within bounds', () => {
  expect([16 / 9, 1, 9 / 16, 0.1].map(tileWidth)).toEqual([240, 160, 96, 96])
})

describe('attached videos', () => {
  const path = 'verde-attachment:0123456789abcdef0123456789abcdef'
  const url = '/api/attachment/video?workspace_id=ws&thread_id=t+1&id=0123456789abcdef0123456789abcdef'

  test('only stored references to videos qualify', () => {
    expect(attachedVideo({ path, mime: 'video/quicktime', name: 'Trip' }, 'ws', 't 1'))
      .toEqual({ name: 'Trip', url, download: `${url}&download=1` })
    expect(attachedVideo({ path, mime: 'application/octet-stream', name: 'a.MP4' }, 'ws', 't')?.name).toBe('a.MP4')
    for (const file of [
      { path, mime: 'application/pdf', name: 'a.mp4' },
      { path, mime: 'application/octet-stream', name: 'a.bin' },
      { path: '/w/a.mp4', mime: 'video/mp4', name: 'a.mp4' },
      { path: 'verde-attachment:../../etc/passwd', mime: 'video/mp4', name: 'a.mp4' },
    ]) expect(attachedVideo(file, 'ws', 't')).toBeNull()
    expect(attachedVideo({ path, mime: 'video/mp4', name: 'a.mp4' }, 'ws', undefined)).toBeNull()
  })

  test('a host that cannot serve one leaves the chip', async () => {
    const asked = []
    globalThis.fetch = async (input, init) => { asked.push([input, init?.method]); return new Response(null, { status: 404 }) }
    expect(await loadThumbnail('m1', path, url)).toEqual({ state: 'missing' })
    expect(asked).toEqual([[url, 'HEAD']])
  })
})
