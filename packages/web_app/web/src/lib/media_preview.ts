//! Thumbnails for the image/video paths a settled chat message links to.
//! Bytes come only from the authenticated, workspace-confined `/api/file`.
//! Decoded thumbnails live in memory (LRU); nothing is stored on disk.

import { filePathFromHref } from './citations'
import { mediaKind } from './file_preview'
import { attachedVideoUrl, workspaceFileUrl } from './live'
import type { Attachment } from './types'

export const MAX_PREVIEWS_PER_MESSAGE = 12
export const MAX_IMAGE_BYTES = 16 * 1024 * 1024
export const MAX_METERED_IMAGE_BYTES = 4 * 1024 * 1024
const MAX_CACHE_BYTES = 24 * 1024 * 1024
const MAX_CACHED_ENTRIES = 500
/// A file that was missing may be written later.
const MISS_TTL_MS = 60_000
const MAX_ACTIVE = 2
/// A tile is at most 240x160 CSS px; this stays sharp on 3x screens.
const THUMB_WIDTH = 720
const THUMB_HEIGHT = 480
const POSTER_TIMEOUT_MS = 15_000

export type Thumbnail =
  | { state: 'ready'; url: string; aspect: number; duration?: number }
  /// The file exists but has no picture: a play/open tile is shown.
  | { state: 'plain'; duration?: number }
  /// Not viewable: the tile goes away and the inline link remains.
  | { state: 'missing' }

/// Distinct media paths linked by rendered markdown, in order. Reading the
/// sanitized HTML keeps this in step with what is clickable, and skips fenced
/// code.
export function mediaPathsFromHtml(html: string, origin = location.origin, parse = parseHtml): string[] {
  if (!html.includes('<a ')) return []
  const out = new Set<string>()
  for (const anchor of parse(html).querySelectorAll('a[href]')) {
    const path = filePathFromHref(anchor.getAttribute('href'), origin)
    if (path && mediaKind(path)) out.add(path)
    if (out.size >= MAX_PREVIEWS_PER_MESSAGE) break
  }
  return [...out]
}

const VIDEO_MIMES = new Set(['video/mp4', 'video/x-m4v', 'video/quicktime', 'video/webm'])

/// The store id of a video the user attached, or null for any other file. Only
/// a stored reference qualifies; a path never does.
export function attachedVideoId(file: Attachment): string | null {
  const id = /^verde-attachment:([0-9a-f]{32})$/.exec(file.path)?.[1]
  if (!id) return null
  const mime = file.mime.toLowerCase()
  const video = VIDEO_MIMES.has(mime) || (mime === 'application/octet-stream' && mediaKind(file.name ?? '') === 'video')
  return video ? id : null
}

export type AttachedVideo = { name: string; url: string; download: string }

export function attachedVideo(file: Attachment, workspace_id: string, thread_id: string | undefined): AttachedVideo | null {
  const id = attachedVideoId(file)
  if (!id || !thread_id) return null
  return {
    name: file.name || 'Video',
    url: attachedVideoUrl(workspace_id, thread_id, id),
    download: attachedVideoUrl(workspace_id, thread_id, id, true),
  }
}

/// The media box is always 160 tall; its width follows the picture.
export function tileWidth(aspect: number): number {
  return Math.round(Math.min(240, Math.max(96, 160 * aspect)))
}

function parseHtml(html: string): ParentNode {
  return new DOMParser().parseFromString(html, 'text/html')
}

export function durationLabel(seconds: number): string {
  const total = Math.max(0, Math.round(seconds))
  const minutes = Math.floor(total / 60)
  const tail = String(total % 60).padStart(2, '0')
  return minutes < 60 ? `${minutes}:${tail}` : `${Math.floor(minutes / 60)}:${String(minutes % 60).padStart(2, '0')}:${tail}`
}

/// Mobile data or the browser's data saver (Chromium only; others: false).
export function meteredConnection(): boolean {
  const connection = (navigator as Navigator & { connection?: { saveData?: boolean; type?: string } }).connection
  return connection?.saveData === true || connection?.type === 'cellular'
}

/// LRU over thumbnail sizes, plus misses remembered for a minute.
export class ThumbnailCache {
  private readonly entries = new Map<string, { thumb: Thumbnail; bytes: number; at: number }>()
  private bytes = 0
  private readonly limit: number
  private readonly release: (url: string) => void
  constructor(limit = MAX_CACHE_BYTES, release = (url: string) => URL.revokeObjectURL(url)) {
    this.limit = limit
    this.release = release
  }

  get(key: string, now = Date.now()): Thumbnail | undefined {
    const entry = this.entries.get(key)
    if (!entry) return undefined
    if (entry.thumb.state === 'missing' && now - entry.at > MISS_TTL_MS) {
      this.drop(key)
      return undefined
    }
    this.entries.delete(key)
    this.entries.set(key, entry)
    return entry.thumb
  }

  put(key: string, thumb: Thumbnail, bytes: number, now = Date.now()): void {
    this.drop(key)
    this.entries.set(key, { thumb, bytes, at: now })
    this.bytes += bytes
    while (this.entries.size > 1 && (this.bytes > this.limit || this.entries.size > MAX_CACHED_ENTRIES)) {
      this.drop(this.entries.keys().next().value!)
    }
  }

  private drop(key: string): void {
    const entry = this.entries.get(key)
    if (!entry) return
    this.entries.delete(key)
    this.bytes -= entry.bytes
    // An image already on screen keeps its pixels after its URL is revoked.
    if (entry.thumb.state === 'ready') this.release(entry.thumb.url)
  }
}

const cache = new ThumbnailCache()
const pending = new Map<string, Promise<Thumbnail>>()
let active = 0
const waiting: (() => void)[] = []

/// `scope` is the message id: a later message that links a regenerated file at
/// the same path must not show the old picture.
const cacheKey = (scope: string, path: string) => `${scope}\n${path}`

export function cachedThumbnail(scope: string, path: string): Thumbnail | undefined {
  return cache.get(cacheKey(scope, path))
}

/// `video_url` streams an attached video; `path` is then only its cache key.
export function loadThumbnail(scope: string, path: string, video_url?: string): Promise<Thumbnail> {
  const key = cacheKey(scope, path)
  const known = cache.get(key)
  if (known) return Promise.resolve(known)
  const running = pending.get(key)
  if (running) return running
  const job = limited(async () => {
    try {
      const made = video_url || mediaKind(path) === 'video' ? await videoThumbnail(video_url ?? workspaceFileUrl(path)) : await imageThumbnail(path)
      cache.put(key, made.thumb, made.bytes)
      return made.thumb
    } catch {
      // Offline or a server hiccup: not remembered, so a remount tries again.
      return { state: 'missing' } as const
    } finally {
      pending.delete(key)
    }
  })
  pending.set(key, job)
  return job
}

/// Thumbnail for a chat-attached image loaded through `chat.attachment.read`.
/// Shares the LRU cache, concurrency cap and metered-connection limits.
export function loadAttachmentImageThumbnail(
  scope: string,
  cacheId: string,
  readBlob: (maxBytes: number) => Promise<{ status: 'ok'; blob: Blob } | { status: 'too_large' } | { status: 'error' }>,
): Promise<Thumbnail> {
  const key = cacheKey(scope, cacheId)
  const known = cache.get(key)
  if (known) return Promise.resolve(known)
  const running = pending.get(key)
  if (running) return running
  const job = limited(async () => {
    try {
      const metered = meteredConnection()
      const limit = metered ? MAX_METERED_IMAGE_BYTES : MAX_IMAGE_BYTES
      const loaded = await readBlob(limit)
      if (loaded.status === 'too_large') {
        const made: Made = metered ? { thumb: { state: 'plain' }, bytes: 0 } : MISSING
        cache.put(key, made.thumb, made.bytes)
        return made.thumb
      }
      if (loaded.status !== 'ok') {
        cache.put(key, MISSING.thumb, 0)
        return MISSING.thumb
      }
      const made = await blobThumbnail(loaded.blob)
      cache.put(key, made.thumb, made.bytes)
      return made.thumb
    } catch {
      return { state: 'missing' } as const
    } finally {
      pending.delete(key)
    }
  })
  pending.set(key, job)
  return job
}

async function blobThumbnail(blob: Blob): Promise<Made> {
  let bitmap: ImageBitmap
  try {
    bitmap = await createImageBitmap(blob)
  } catch {
    return MISSING
  }
  try {
    return await snapshot(bitmap, bitmap.width, bitmap.height) ?? MISSING
  } finally {
    bitmap.close()
  }
}

async function limited<T>(run: () => Promise<T>): Promise<T> {
  if (active >= MAX_ACTIVE) await new Promise<void>((resolve) => waiting.push(resolve))
  else active += 1
  try {
    return await run()
  } finally {
    // Hand the slot straight to the next waiter.
    const next = waiting.shift()
    if (next) next()
    else active -= 1
  }
}

type Made = { thumb: Thumbnail; bytes: number }
const MISSING: Made = { thumb: { state: 'missing' }, bytes: 0 }

/// Settled refusals are remembered; anything else throws as transient.
function refused(response: Response): boolean {
  if (response.ok) return false
  if ([400, 403, 404, 413, 415].includes(response.status)) return true
  throw new Error('transient')
}

async function imageThumbnail(path: string): Promise<Made> {
  const abort = new AbortController()
  const response = await fetch(workspaceFileUrl(path), { credentials: 'same-origin', signal: abort.signal })
  if (refused(response)) return MISSING
  const size = Number(response.headers.get('content-length') ?? 0)
  if (size > MAX_IMAGE_BYTES || (size > MAX_METERED_IMAGE_BYTES && meteredConnection())) {
    abort.abort()
    return size > MAX_IMAGE_BYTES ? MISSING : { thumb: { state: 'plain' }, bytes: 0 }
  }
  const blob = await response.blob()
  let bitmap: ImageBitmap
  try {
    bitmap = await createImageBitmap(blob)
  } catch {
    return MISSING
  }
  try {
    return await snapshot(bitmap, bitmap.width, bitmap.height) ?? MISSING
  } finally {
    bitmap.close()
  }
}

async function videoThumbnail(url: string): Promise<Made> {
  if (refused(await fetch(url, { method: 'HEAD', credentials: 'same-origin' }))) return MISSING
  // The browser decides how far it reads ahead for a poster, so on mobile data
  // nothing is read until the user taps play.
  if (meteredConnection()) return { thumb: { state: 'plain' }, bytes: 0 }
  const video = document.createElement('video')
  video.muted = true
  video.playsInline = true
  video.preload = 'metadata'
  try {
    const drawn = await new Promise<boolean>((resolve) => {
      const timer = setTimeout(() => resolve(false), POSTER_TIMEOUT_MS)
      const settle = (ok: boolean) => { clearTimeout(timer); resolve(ok) }
      video.onerror = () => settle(false)
      // Safari decodes no frame from metadata alone; an explicit seek to the
      // first one (just past 0, or it is skipped as a no-op) makes it.
      video.onloadedmetadata = () => { video.currentTime = 0.001 }
      video.onseeked = () => settle(true)
      video.src = url
    })
    const duration = Number.isFinite(video.duration) ? video.duration : undefined
    const made = drawn ? await snapshot(video, video.videoWidth, video.videoHeight).catch(() => null) : null
    if (made?.thumb.state === 'ready') return { thumb: { ...made.thumb, duration }, bytes: made.bytes }
    return { thumb: { state: 'plain', duration }, bytes: 0 }
  } finally {
    // Stops the read-ahead.
    video.onerror = null
    video.removeAttribute('src')
    video.load()
  }
}

async function snapshot(source: CanvasImageSource, width: number, height: number): Promise<Made | null> {
  if (width <= 0 || height <= 0) return null
  const scale = Math.min(1, THUMB_WIDTH / width, THUMB_HEIGHT / height)
  const canvas = document.createElement('canvas')
  canvas.width = Math.max(1, Math.round(width * scale))
  canvas.height = Math.max(1, Math.round(height * scale))
  const context = canvas.getContext('2d')
  if (!context) return null
  context.drawImage(source, 0, 0, canvas.width, canvas.height)
  const blob = await new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, 'image/webp', 0.85))
  if (!blob) return null
  return { thumb: { state: 'ready', url: URL.createObjectURL(blob), aspect: width / height }, bytes: blob.size }
}
