import { fileCitationName } from './citations'
import { officePreviewUrl, workspaceFileUrl } from './live'

const IMAGE_EXTS = new Set(['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp'])
const VIDEO_EXTS = new Set(['mp4', 'm4v', 'mov', 'webm'])
const MARKDOWN_EXTS = new Set(['md', 'markdown'])
const OFFICE_EXTS = new Set(['pptx', 'ppt', 'odp', 'docx', 'doc', 'odt', 'xlsx', 'xls', 'ods', 'rtf'])
/// The gateway refuses these inline (they would run in its origin) and serves
/// them only as `download=1` attachments.
const ATTACHMENT_EXTS = new Set(['html', 'htm', 'svg', 'js', 'mjs', 'cjs', 'wasm'])

export function extOf(path: string): string {
  const name = fileCitationName(path)
  const dot = name.lastIndexOf('.')
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : ''
}

export function isOfficePreviewPath(path: string): boolean {
  return OFFICE_EXTS.has(extOf(path))
}

/// Raster images and videos that get an inline chat preview.
export function mediaKind(path: string): 'image' | 'video' | null {
  const ext = extOf(path)
  return IMAGE_EXTS.has(ext) ? 'image' : VIDEO_EXTS.has(ext) ? 'video' : null
}

export type FilePreview =
  | { kind: 'image'; url: string }
  /// `url` streams from the gateway with Range requests; never a blob.
  | { kind: 'video'; url: string }
  | { kind: 'pdf' | 'office'; data: ArrayBuffer }
  | { kind: 'markdown' | 'text'; text: string }
  | { kind: 'none'; reason: string }

/// Fetch with the session cookie. Safari's PDF plugin re-requests iframe
/// `/api/file` without cookies and renders JSON as the empty sad-document
/// page, so PDF/office bytes are handed to the in-app canvas renderer.
export async function loadFilePreview(path: string): Promise<FilePreview> {
  const ext = extOf(path)
  if (IMAGE_EXTS.has(ext)) {
    return await loadBinary(workspaceFileUrl(path), { kind: 'image', mime: imageMime(ext) })
  }
  if (VIDEO_EXTS.has(ext)) {
    return await loadVideo(workspaceFileUrl(path))
  }
  if (ext === 'svg') {
    // An <img> never runs SVG scripts or loads its external resources.
    return await loadBinary(workspaceFileUrl(path, true), { kind: 'image', mime: 'image/svg+xml' })
  }
  if (ext === 'pdf') {
    return await loadBinary(workspaceFileUrl(path), { kind: 'pdf' })
  }
  if (OFFICE_EXTS.has(ext)) {
    return await loadBinary(officePreviewUrl(path), { kind: 'office' })
  }
  const response = await fetch(workspaceFileUrl(path, ATTACHMENT_EXTS.has(ext)), { credentials: 'same-origin' })
  if (!response.ok) return previewFailure(response)
  const text = await response.text()
  if (text.includes('\u0000')) return { kind: 'none', reason: 'No preview for binary files.' }
  return { kind: MARKDOWN_EXTS.has(ext) ? 'markdown' : 'text', text }
}

export async function loadVideo(url: string): Promise<FilePreview> {
  // The media element cannot say why it failed, so ask for the status first.
  const response = await fetch(url, { method: 'HEAD', credentials: 'same-origin' })
  return response.ok ? { kind: 'video', url } : { kind: 'none', reason: headFailure(response.status) }
}

export function revokeFilePreview(preview: FilePreview | undefined): void {
  if (preview?.kind === 'image' && preview.url.startsWith('blob:')) URL.revokeObjectURL(preview.url)
}

async function loadBinary(
  url: string,
  target: { kind: 'image'; mime: string } | { kind: 'pdf' } | { kind: 'office' },
): Promise<FilePreview> {
  const response = await fetch(url, { credentials: 'same-origin' })
  if (!response.ok) return previewFailure(response)
  const data = await response.arrayBuffer()
  if (data.byteLength === 0) return { kind: 'none', reason: 'file is empty' }
  if (target.kind === 'image') {
    return { kind: 'image', url: URL.createObjectURL(new Blob([data], { type: target.mime })) }
  }
  return { kind: target.kind, data }
}

function headFailure(status: number): string {
  if (status === 403) return 'path outside workspace'
  if (status === 404) return 'file not found'
  return `could not load file (${status})`
}

async function previewFailure(response: Response): Promise<FilePreview> {
  const payload = (await response.json().catch(() => null)) as { error?: string } | null
  return {
    kind: 'none',
    reason: payload?.error?.replaceAll('_', ' ') ?? `could not load file (${response.status})`,
  }
}

function imageMime(ext: string): string {
  if (ext === 'jpg') return 'image/jpeg'
  return `image/${ext}`
}
