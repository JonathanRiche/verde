import { For, Show, createMemo, createSignal, onCleanup, onMount, type JSX } from 'solid-js'

import { fileCitationName } from '../lib/citations'
import { mediaKind } from '../lib/file_preview'
import { cachedThumbnail, durationLabel, loadThumbnail, mediaPathsFromHtml, tileWidth, type AttachedVideo, type Thumbnail } from '../lib/media_preview'
import { openFileViewer, openVideoViewer } from './FileViewer'
import { Icon } from './Icons'

/// Thumbnails of the images and videos a settled message links to. The links
/// themselves stay as they are; `scope` is the message id.
export function MediaPreviews(props: { html: string; scope: string }) {
  const paths = createMemo(() => mediaPathsFromHtml(props.html))
  return (
    <Show when={paths().length > 0}>
      <div class="media-strip scrollbar-thin">
        <For each={paths()}>{(path) => <MediaTile path={path} scope={props.scope} />}</For>
      </div>
    </Show>
  )
}

/// `attached` is a video the user sent; `path` is then its stored reference.
/// `fallback` stays when nothing can be shown.
export function MediaTile(props: { path: string; scope: string; attached?: AttachedVideo; fallback?: JSX.Element }) {
  const video = props.attached !== undefined || mediaKind(props.path) === 'video'
  const name = props.attached?.name ?? fileCitationName(props.path)
  const [thumb, setThumb] = createSignal<Thumbnail | undefined>(cachedThumbnail(props.scope, props.path))
  let tile: HTMLButtonElement | undefined

  onMount(() => {
    if (thumb() || !tile) return
    let live = true
    // Only tiles that scroll into view fetch anything.
    const observer = new IntersectionObserver((entries) => {
      if (!entries.some((entry) => entry.isIntersecting)) return
      observer.disconnect()
      void loadThumbnail(props.scope, props.path, props.attached?.url).then((loaded) => { if (live) setThumb(loaded) })
    }, { rootMargin: '200px', scrollMargin: '200px' } as IntersectionObserverInit)
    observer.observe(tile)
    onCleanup(() => { live = false; observer.disconnect() })
  })

  const picture = () => { const current = thumb(); return current?.state === 'ready' ? current : null }
  const duration = () => {
    const current = thumb()
    return current && current.state !== 'missing' && current.duration !== undefined ? durationLabel(current.duration) : null
  }
  const label = () => video ? `Play video ${name}${duration() ? `, ${duration()}` : ''}` : `Image ${name}`
  return (
    <Show when={thumb()?.state !== 'missing'} fallback={props.fallback}>
      <button
        type="button"
        class="media-tile"
        ref={(node) => { tile = node }}
        aria-label={label()}
        title={props.attached ? name : props.path}
        onClick={() => props.attached ? openVideoViewer(props.attached, true) : openFileViewer(props.path, video)}
      >
        <span class="media-tile-frame" classList={{ plain: !picture(), video, 'animate-pulse': !thumb() }}
          style={{ width: `${tileWidth(picture()?.aspect ?? (video ? 16 / 9 : 1))}px` }}>
          <Show when={picture()} fallback={<Show when={thumb() && !video}><Icon name="paperclip" class="h-6 w-6" /></Show>}>
            {(ready) => <img src={ready().url} alt="" />}
          </Show>
          <Show when={video && thumb()}>
            <span class="media-tile-play" aria-hidden="true">
              <svg viewBox="0 0 24 24" width="20" height="20" fill="currentColor"><path d="M8 5.5v13l11-6.5z" /></svg>
            </span>
          </Show>
          <Show when={duration()}><span class="media-tile-time" aria-hidden="true">{duration()}</span></Show>
        </span>
        <span class="media-tile-name">{name}</span>
      </button>
    </Show>
  )
}
