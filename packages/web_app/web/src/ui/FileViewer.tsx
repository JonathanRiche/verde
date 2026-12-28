import { Match, Show, Switch, createEffect, createMemo, createResource, createSignal, onCleanup, onMount } from 'solid-js'

import { fileCitationName, filePathFromHref } from '../lib/citations'
import { isOfficePreviewPath, loadFilePreview, loadVideo, mediaKind, revokeFilePreview, type FilePreview } from '../lib/file_preview'
import { workspaceFileUrl } from '../lib/live'
import type { AttachedVideo } from '../lib/media_preview'
import { renderMarkdown } from '../lib/markdown'
import { splitSkillHeader } from '../lib/skill_uses'
import { Icon } from './Icons'
import { containModalFocus } from './Overlays'
import { PdfPages } from './PdfPages'

/// `path` is a host file; an `image` is a chat attachment the gateway already
/// serves at `url` (it has no workspace path), as is `video`. `play` starts a video at once:
/// set only when the user pressed a play button.
type ViewerTarget =
  | { path: string; play?: boolean }
  | { image: string; name: string }
  | { attachmentImage: string; load: () => Promise<FilePreview> }
  | { video: AttachedVideo; name: string; play: boolean }
  | SkillTarget
/// A skill an agent opened, often outside every workspace: the caller reads
/// it over RPC, so there is no file route and no download. `path` is display only.
interface SkillTarget { skill: string; path: string; load: () => Promise<FilePreview> }

// Module-level signal so transcript rows can open the viewer without
// threading state through the pane tree.
const [viewerTarget, setViewerTarget] = createSignal<ViewerTarget | null>(null)

/// Read by the global notice toast.
export const fileViewerOpen = () => viewerTarget() != null

export function openFileViewer(path: string, play = false): void {
  setViewerTarget({ path, play })
}

export function openImageViewer(url: string, name: string): void {
  setViewerTarget({ image: url, name })
}

export function openAttachmentImageViewer(name: string, load: () => Promise<FilePreview>): void {
  setViewerTarget({ attachmentImage: name, load })
}

export function openVideoViewer(video: AttachedVideo, play: boolean): void {
  setViewerTarget({ video, name: video.name, play })
}

export function openSkillViewer(name: string, path: string, load: () => Promise<FilePreview>): void {
  setViewerTarget({ skill: name, path, load })
}

/// Delegated click handler for markdown bodies: file chips and absolute
/// workspace links open the in-app viewer instead of a JSON 404 page.
export function handleFileCitationClick(event: MouseEvent): void {
  const target = event.target as HTMLElement | null
  const anchor = target?.closest?.('a')
  if (!anchor || event.defaultPrevented || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
    return
  }
  const path = filePathFromHref(anchor.getAttribute('href'))
  if (!path) return
  event.preventDefault()
  openFileViewer(path)
}

export function FileViewer() {
  const [preview] = createResource(viewerTarget, async (target): Promise<FilePreview> =>
    'image' in target ? { kind: 'image', url: target.image }
      : 'attachmentImage' in target ? target.load()
      : 'video' in target ? loadVideo(target.video.url)
      : 'skill' in target ? target.load()
      : loadFilePreview(target.path))
  const close = () => setViewerTarget(null)
  let panel: HTMLDivElement | undefined
  containModalFocus(fileViewerOpen, () => panel, () => panel)

  createEffect(() => {
    const current = preview()
    onCleanup(() => revokeFilePreview(current))
  })

  onMount(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && viewerTarget() && !document.fullscreenElement) {
        event.stopPropagation()
        close()
      }
    }
    window.addEventListener('keydown', onKey, true)
    onCleanup(() => window.removeEventListener('keydown', onKey, true))
  })

  return (
    <Show when={viewerTarget()}>
      {(target) => {
        const path = () => { const current = target(); return 'skill' in current ? 'SKILL.md' : 'path' in current ? current.path : 'attachmentImage' in current ? current.attachmentImage : current.name }
        const title = () => { const current = target(); return 'skill' in current ? current.skill : fileCitationName(path()) }
        const subtitle = () => { const current = target(); return 'path' in current ? current.path || 'Skill' : 'Chat attachment' }
        const downloadUrl = () => {
          const current = target()
          if ('image' in current) return current.image
          if ('attachmentImage' in current) {
            const loaded = preview()
            return loaded?.kind === 'image' ? loaded.url : ''
          }
          if ('video' in current) return current.video.download
          if ('skill' in current) return ''
          return workspaceFileUrl(current.path, true)
        }
        const play = () => { const current = target(); return 'play' in current && current.play === true }
        return (
        <div class="anim-fade fixed inset-0 z-50 bg-black/55" onClick={close}>
          <div
            ref={(node) => { panel = node }}
            role="dialog"
            aria-modal="true"
            aria-label={title()}
            tabindex="-1"
            class={`file-viewer anim-pop outline-none mx-auto mt-[6vh] flex h-[86vh] flex-col overflow-hidden rounded-[10px] border border-[var(--border-muted)] bg-[var(--panel)] shadow-[0_24px_80px_rgba(0,0,0,0.55)] ${
              preview()?.kind === 'video' || extLooksWide(path())
                ? 'w-[min(1360px,calc(100vw-1.5rem))]'
                : 'w-[min(920px,calc(100vw-1.5rem))]'
            }`}
            onClick={(event) => event.stopPropagation()}
          >
            <header class="flex shrink-0 items-center gap-2 border-b border-[var(--border-muted)] px-4 py-2.5">
              <div class="min-w-0 flex-1">
                <div class="truncate text-[14px] font-medium">{title()}</div>
                <div class="mono truncate text-[11px] text-[var(--text-subtle)]">{subtitle()}</div>
              </div>
              <Show when={downloadUrl()}>
                <a
                  class="shrink-0 rounded-[7px] border border-[var(--border-muted)] px-3 py-1.5 text-[12px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]"
                  href={downloadUrl()}
                  download={fileCitationName(path())}
                >
                  Download
                </a>
              </Show>
              <button
                type="button"
                class="grid h-8 w-8 shrink-0 place-items-center rounded-[7px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]"
                onClick={close}
                aria-label="Close file viewer"
              >
                <Icon name="close" class="h-4 w-4" />
              </button>
            </header>
            <div class="relative min-h-0 flex-1 overflow-hidden bg-[var(--chat-black)]">
              <Show
                when={!preview.loading}
                fallback={
                  <p class="px-5 py-6 text-[13px] text-[var(--text-subtle)]">
                    {isOfficePreviewPath(path()) ? 'Converting document for preview…' : 'Loading…'}
                  </p>
                }
              >
                <Switch>
                  <Match when={preview()?.kind === 'image'}>
                    <div class="grid h-full place-items-center p-4">
                      <img
                        src={(preview() as { url: string }).url}
                        alt={fileCitationName(path())}
                        class="max-h-full max-w-full rounded-[8px] bg-white object-contain"
                      />
                    </div>
                  </Match>
                  <Match when={preview()?.kind === 'video'}>
                    <VideoFile url={(preview() as { url: string }).url} path={path()} download={downloadUrl()} play={play()} />
                  </Match>
                  <Match when={preview()?.kind === 'pdf' || preview()?.kind === 'office'}>
                    <PdfPages data={(preview() as { data: ArrayBuffer }).data} />
                  </Match>
                  <Match when={preview()?.kind === 'markdown'}>
                    <div class="h-full overflow-y-auto scrollbar-thin">
                      <MarkdownFile text={(preview() as { text: string }).text} skill={'skill' in target()} />
                    </div>
                  </Match>
                  <Match when={preview()?.kind === 'text'}>
                    <pre class="mono h-full max-w-full overflow-y-auto whitespace-pre-wrap break-words px-5 py-4 text-[12.5px] leading-[1.5] text-[var(--text-muted)] scrollbar-thin">
                      {(preview() as { text: string }).text}
                    </pre>
                  </Match>
                  <Match when={preview()?.kind === 'none'}>
                    <div class="grid h-full place-items-center p-6 text-center">
                      <div>
                        <p class="text-[14px] text-[var(--text-muted)]" role="status">
                          {(preview() as { reason: string }).reason}
                        </p>
                        <Show when={downloadUrl()}>
                          <a
                            class="mt-3 inline-block rounded-[7px] bg-[var(--accent)] px-4 py-2 text-[13px] text-[#06210f]"
                            href={downloadUrl()}
                            download={fileCitationName(path())}
                          >
                            Download file
                          </a>
                        </Show>
                      </div>
                    </div>
                  </Match>
                </Switch>
              </Show>
            </div>
          </div>
        </div>
        )
      }}
    </Show>
  )
}

/// A skill's `---` header shows as plain text between two rules, as on desktop.
function MarkdownFile(props: { text: string; skill: boolean }) {
  const split = createMemo(() => (props.skill ? splitSkillHeader(props.text) : null))
  return (
    <div class="px-5 py-4">
      <Show when={split()}>
        {(parts) => (
          <div class="markdown">
            <hr class="mb-3 border-[var(--border-muted)]" />
            <div class="cursor-text whitespace-pre-wrap break-words select-text">{parts().header}</div>
            <hr class="my-3 border-[var(--border-muted)]" />
          </div>
        )}
      </Show>
      <div class="markdown" innerHTML={renderMarkdown(split()?.body ?? props.text)} />
    </div>
  )
}

/// Streams from the gateway; the browser asks for byte ranges as it plays.
function VideoFile(props: { url: string; path: string; download: string; play: boolean }) {
  let video: HTMLVideoElement | undefined
  const [failed, setFailed] = createSignal(false)
  onMount(() => {
    video?.focus({ preventScroll: true })
    // A browser may still refuse to start with sound; the controls remain.
    if (props.play) void video?.play().catch(() => {})
  })
  onCleanup(() => {
    // Dropping the element alone may leave the download running.
    video?.pause()
    video?.removeAttribute('src')
    video?.load()
  })
  return (
    <Show
      when={!failed()}
      fallback={
        <div class="grid h-full place-items-center p-6 text-center">
          <div>
            <p class="text-[14px] text-[var(--text-muted)]">This browser can't play this video. Download it to open it in another app.</p>
            <a
              class="mt-3 inline-block rounded-[7px] bg-[var(--accent)] px-4 py-2 text-[13px] text-[#06210f]"
              href={props.download}
              download={fileCitationName(props.path)}
            >
              Download file
            </a>
          </div>
        </div>
      }
    >
      <video
        ref={(node) => { video = node }}
        src={props.url}
        controls
        playsinline
        preload="metadata"
        tabindex="0"
        aria-label={`Video ${fileCitationName(props.path)}`}
        class="media-player h-full w-full bg-black object-contain"
        onError={() => setFailed(true)}
      />
    </Show>
  )
}

function extLooksWide(path: string): boolean {
  return path.toLowerCase().endsWith('.pdf') || mediaKind(path) === 'video' || isOfficePreviewPath(path)
}
