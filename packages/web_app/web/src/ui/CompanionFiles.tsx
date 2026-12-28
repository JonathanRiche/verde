import { For, Match, Show, Switch, createEffect, createMemo, createSignal, on, onCleanup, onMount } from 'solid-js'

import type { Companion } from '../lib/companion'
import {
  COMPANION_FILES_CAPABILITY, COMPANION_FILES_UNSUPPORTED, canOpenCompanionFile, companionFileAriaLabel,
  companionFileMeta, fileMediaKind, loadCompanionFilesPage, readChatAttachmentImage,
  type CompanionFile, type CompanionFilesFilter,
} from '../lib/companion_r2'
import { call } from '../lib/companion_state'
import { attachedVideoUrl, hasRuntimeCapability } from '../lib/live'
import { cachedThumbnail, loadAttachmentImageThumbnail, loadThumbnail, type Thumbnail } from '../lib/media_preview'
import type { RpcEnvelope } from '../lib/types'
import { openAttachmentImageViewer, openFileViewer, openVideoViewer } from './FileViewer'
import { Icon, Spinner } from './Icons'

/// Companion Files tab: paged list of files and media shared in a companion's
/// conversations, filtered by sender and opened with the chat's own viewers.

const FOCUS = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent)]'
const BUTTON = `min-h-[32px] cursor-pointer rounded-[7px] border border-[var(--border-muted)] px-2.5 text-[12.5px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40 ${FOCUS}`
const CHIP = (active: boolean) =>
  `min-h-[28px] cursor-pointer rounded-full border px-2.5 text-[12px] transition-colors ${FOCUS} ${
    active
      ? 'border-[var(--accent)] bg-[var(--accent-hover)] font-medium text-[var(--text)]'
      : 'border-[var(--border-muted)] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]'
  }`

type RpcCall = (method: string, params: unknown) => Promise<RpcEnvelope>

export function FilesTab(props: { companion: Companion; rpcCall?: RpcCall; capabilityOverride?: boolean }) {
  const rpcCall: RpcCall = (method, params) => (props.rpcCall ?? call)(method, params)
  const activeId = createMemo(() => props.companion.id)
  const [filter, setFilter] = createSignal<CompanionFilesFilter>('')
  const [files, setFiles] = createSignal<CompanionFile[]>([])
  const [nextCursor, setNextCursor] = createSignal<string | null>(null)
  const [loading, setLoading] = createSignal(false)
  const [loadingMore, setLoadingMore] = createSignal(false)
  const [error, setError] = createSignal<string | null>(null)
  const [loadMoreError, setLoadMoreError] = createSignal<string | null>(null)
  const [unsupported, setUnsupported] = createSignal(false)

  let ticket = 0

  const capabilityKnownUnsupported = createMemo(() => {
    if (props.capabilityOverride !== undefined) return !props.capabilityOverride
    return hasRuntimeCapability(COMPANION_FILES_CAPABILITY) === false
  })

  const isUnsupported = () => capabilityKnownUnsupported() || unsupported()

  const loadFirstPage = async (companionId: string, sharedBy: CompanionFilesFilter, clearExisting: boolean) => {
    const runId = ++ticket
    if (clearExisting) {
      setFiles([])
      setNextCursor(null)
    }
    setError(null)
    setLoadMoreError(null)
    setLoadingMore(false)
    setUnsupported(false)
    if (capabilityKnownUnsupported()) {
      setLoading(false)
      return
    }
    setLoading(true)
    const result = await loadCompanionFilesPage(
      rpcCall,
      { id: companionId, shared_by: sharedBy, cursor: null },
      [],
      () => runId === ticket && activeId() === companionId && filter() === sharedBy,
    )
    if (result.status === 'stale') return
    setLoading(false)
    if (result.status === 'unsupported') {
      setUnsupported(true)
      setFiles([])
      setNextCursor(null)
      return
    }
    if (result.status === 'error') {
      setError(result.message || 'Could not load files.')
      return
    }
    setFiles(result.files)
    setNextCursor(result.next_cursor)
  }

  const loadMore = async () => {
    const cursor = nextCursor()
    if (!cursor || loading() || loadingMore() || isUnsupported()) return
    const companionId = activeId()
    const sharedBy = filter()
    const runId = ++ticket
    setLoadingMore(true)
    setLoadMoreError(null)
    const result = await loadCompanionFilesPage(
      rpcCall,
      { id: companionId, shared_by: sharedBy, cursor },
      files(),
      () => runId === ticket && activeId() === companionId && filter() === sharedBy,
    )
    if (result.status === 'stale') return
    setLoadingMore(false)
    if (result.status === 'unsupported') {
      setUnsupported(true)
      return
    }
    if (result.status === 'error') {
      setLoadMoreError(result.message || 'Could not load more files.')
      return
    }
    setFiles(result.files)
    setNextCursor(result.next_cursor)
  }

  // Reload when the companion changes (resetting filter to All) or when the filter changes.
  // Intentionally does not re-read on `companionsRevision` changes.
  let previousCompanionId = ''
  createEffect(() => {
    const companionId = activeId()
    const switchedCompanion = previousCompanionId !== '' && previousCompanionId !== companionId
    previousCompanionId = companionId
    if (switchedCompanion && filter() !== '') {
      setFilter('')
      return
    }
    void loadFirstPage(companionId, filter(), true)
  })

  // Also react if the host capability becomes known after mount.
  createEffect(on(capabilityKnownUnsupported, (knownUnsupported) => {
    if (knownUnsupported) {
      ticket += 1
      setLoading(false)
      setLoadingMore(false)
    }
  }, { defer: true }))

  const chips = (): Array<{ id: CompanionFilesFilter; label: string }> => [
    { id: '', label: 'All' },
    { id: 'companion', label: `From ${props.companion.name}` },
    { id: 'user', label: 'From you' },
  ]

  const openFile = (file: CompanionFile) => {
    if (!canOpenCompanionFile(file)) return
    if (file.kind === 'path') {
      openFileViewer(file.path, fileMediaKind(file) === 'video')
      return
    }
    if (file.kind === 'attachment') {
      openVideoViewer({
        name: file.name || 'Video',
        url: attachedVideoUrl(file.workspace_id, file.local_thread_id, file.attachment_id),
        download: attachedVideoUrl(file.workspace_id, file.local_thread_id, file.attachment_id, true),
      }, true)
      return
    }
    openAttachmentImageViewer(file.name, async () => {
      const read = await readChatAttachmentImage(rpcCall, {
        workspace_id: file.workspace_id,
        local_thread_id: file.local_thread_id,
        message_id: file.message_id,
        index: file.image_index ?? 0,
      })
      if (read.status === 'ok') return { kind: 'image', url: URL.createObjectURL(read.blob) }
      if (read.status === 'too_large') return { kind: 'none', reason: 'Image is too large to preview.' }
      return { kind: 'none', reason: read.message }
    })
  }

  return (
    <div class="flex flex-col">
      <Show
        when={!isUnsupported()}
        fallback={
          <p class="cursor-text select-text text-[12.5px] text-[var(--text-muted)]">
            {COMPANION_FILES_UNSUPPORTED}
          </p>
        }
      >
        <div role="group" aria-label="Filter files" class="mb-2.5 flex flex-wrap gap-1.5">
          <For each={chips()}>
            {(chip) => (
              <button
                type="button"
                aria-pressed={filter() === chip.id}
                class={CHIP(filter() === chip.id)}
                onClick={() => { if (filter() !== chip.id) setFilter(chip.id) }}
              >
                {chip.label}
              </button>
            )}
          </For>
        </div>

        <Switch>
          <Match when={loading() && files().length === 0}>
            <div class="flex items-center gap-2 py-4 text-[12.5px] text-[var(--text-muted)]" role="status">
              <Spinner class="h-4 w-4" />
              <span>Loading files…</span>
            </div>
          </Match>
          <Match when={error() && files().length === 0}>
            <div class="flex flex-col items-start gap-2 py-2" role="alert">
              <p class="cursor-text select-text text-[12.5px] text-[var(--warning)]">{error()}</p>
              <button type="button" class={BUTTON} onClick={() => void loadFirstPage(activeId(), filter(), false)}>
                Retry
              </button>
            </div>
          </Match>
          <Match when={files().length === 0}>
            <EmptyFilesState filter={filter()} companionName={props.companion.name} />
          </Match>
          <Match when={files().length > 0}>
            <ul class="flex flex-col gap-1.5" aria-label="Shared files">
              <For each={files()}>
                {(file) => (
                  <CompanionFileRow
                    file={file}
                    companionName={props.companion.name}
                    rpcCall={rpcCall}
                    onOpen={() => openFile(file)}
                  />
                )}
              </For>
            </ul>

            <Show when={loadingMore()}>
              <div class="flex items-center justify-center gap-2 py-3 text-[12px] text-[var(--text-muted)]" role="status">
                <Spinner class="h-3.5 w-3.5" />
                <span>Loading more…</span>
              </div>
            </Show>

            <Show when={loadMoreError()}>
              {(message) => (
                <div class="mt-2 flex items-center justify-between gap-2 rounded-[8px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2.5 py-2 text-[12px]" role="alert">
                  <span class="min-w-0 flex-1 cursor-text select-text text-[var(--warning)]">{message()}</span>
                  <button type="button" class={BUTTON} onClick={() => void loadMore()}>Retry</button>
                </div>
              )}
            </Show>

            <Show when={nextCursor() && !loadingMore() && !loadMoreError()}>
              <LoadMoreSentinel onVisible={() => void loadMore()} />
            </Show>
          </Match>
        </Switch>
      </Show>
    </div>
  )
}

function EmptyFilesState(props: { filter: CompanionFilesFilter; companionName: string }) {
  return (
    <Switch>
      <Match when={props.filter === 'companion'}>
        <p class="cursor-text select-text py-6 text-center text-[12.5px] text-[var(--text-muted)]">
          Nothing from {props.companionName} yet
        </p>
      </Match>
      <Match when={props.filter === 'user'}>
        <p class="cursor-text select-text py-6 text-center text-[12.5px] text-[var(--text-muted)]">
          Nothing from you yet
        </p>
      </Match>
      <Match when={props.filter === ''}>
        <div class="cursor-text select-text py-6 text-center text-[12.5px]">
          <p class="font-medium text-[var(--text)]">No files yet</p>
          <p class="mt-1 text-[var(--text-muted)]">Files and media shared in this chat show up here.</p>
        </div>
      </Match>
    </Switch>
  )
}

function LoadMoreSentinel(props: { onVisible: () => void }) {
  let node: HTMLDivElement | undefined
  onMount(() => {
    if (!node || typeof IntersectionObserver === 'undefined') return
    const observer = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) props.onVisible()
    }, { rootMargin: '200px' })
    observer.observe(node)
    onCleanup(() => observer.disconnect())
  })
  return <div ref={(el) => { node = el }} class="h-2 w-full" aria-hidden="true" />
}

function CompanionFileRow(props: {
  file: CompanionFile
  companionName: string
  rpcCall: RpcCall
  onOpen: () => void
}) {
  const openable = () => canOpenCompanionFile(props.file)
  const media = () => (props.file.state === 'available' ? fileMediaKind(props.file) : null)
  const meta = () => companionFileMeta(props.file, props.companionName)
  const ariaLabel = () => companionFileAriaLabel(props.file, props.companionName)

  const content = () => (
    <>
      <Show
        when={media()}
        fallback={
          <span
            class="grid h-14 w-14 shrink-0 place-items-center rounded-[8px] border border-[var(--border-muted)] bg-[var(--panel)] text-[var(--text-subtle)]"
            aria-hidden="true"
          >
            <Icon name="file" class="h-5 w-5" />
          </span>
        }
      >
        {(kind) => <FileThumb file={props.file} media={kind()} rpcCall={props.rpcCall} />}
      </Show>
      <span class="min-w-0 flex-1">
        <span class="block truncate font-medium text-[var(--text)]">{props.file.name}</span>
        <Show when={meta()}>
          {(line) => <span class="mt-0.5 block truncate text-[11.5px] text-[var(--text-subtle)]">{line()}</span>}
        </Show>
      </span>
    </>
  )

  return (
    <li>
      <Show
        when={openable()}
        fallback={
          <div
            class="flex w-full items-center gap-2.5 rounded-[10px] border border-[var(--border-muted)] bg-[var(--chat-black)] p-2 text-left text-[12.5px] opacity-55"
            aria-label={ariaLabel()}
          >
            {content()}
          </div>
        }
      >
        <button
          type="button"
          class={`flex w-full cursor-pointer items-center gap-2.5 rounded-[10px] border border-[var(--border-muted)] bg-[var(--chat-black)] p-2 text-left text-[12.5px] hover:bg-[var(--accent-hover)] ${FOCUS}`}
          aria-label={ariaLabel()}
          title={props.file.kind === 'path' ? props.file.path : props.file.name}
          onClick={props.onOpen}
        >
          {content()}
        </button>
      </Show>
    </li>
  )
}

function FileThumb(props: { file: CompanionFile; media: 'image' | 'video'; rpcCall: RpcCall }) {
  const scope = props.file.message_id || props.file.key
  const cacheId =
    props.file.kind === 'path' ? props.file.path
      : props.file.kind === 'attachment' ? `verde-attachment:${props.file.attachment_id}`
      : `chat-image:${props.file.workspace_id}:${props.file.local_thread_id}:${props.file.message_id}:${props.file.image_index ?? 0}`

  const [thumb, setThumb] = createSignal<Thumbnail | undefined>(cachedThumbnail(scope, cacheId))
  let frame: HTMLSpanElement | undefined

  onMount(() => {
    if (thumb() || !frame || typeof IntersectionObserver === 'undefined') return
    let live = true
    const observer = new IntersectionObserver((entries) => {
      if (!entries.some((entry) => entry.isIntersecting)) return
      observer.disconnect()
      const load = (): Promise<Thumbnail> => {
        if (props.file.kind === 'path') {
          return loadThumbnail(scope, props.file.path)
        }
        if (props.file.kind === 'attachment') {
          const url = attachedVideoUrl(props.file.workspace_id, props.file.local_thread_id, props.file.attachment_id)
          return loadThumbnail(scope, cacheId, url)
        }
        return loadAttachmentImageThumbnail(scope, cacheId, async (maxBytes) => {
          const read = await readChatAttachmentImage(props.rpcCall, {
            workspace_id: props.file.workspace_id,
            local_thread_id: props.file.local_thread_id,
            message_id: props.file.message_id,
            index: props.file.image_index ?? 0,
          }, maxBytes)
          if (read.status === 'ok') return { status: 'ok', blob: read.blob }
          if (read.status === 'too_large') return { status: 'too_large' }
          return { status: 'error' }
        })
      }
      void load().then((loaded) => { if (live) setThumb(loaded) })
    }, { rootMargin: '200px' })
    observer.observe(frame)
    onCleanup(() => { live = false; observer.disconnect() })
  })

  const picture = () => {
    const current = thumb()
    return current?.state === 'ready' ? current : null
  }
  const isVideo = () => props.media === 'video'

  return (
    <span
      ref={(node) => { frame = node }}
      class={`relative grid h-14 w-14 shrink-0 place-items-center overflow-hidden rounded-[8px] border border-[var(--border-muted)] ${
        isVideo() ? 'bg-[#111]' : 'bg-[var(--panel)]'
      } ${!thumb() ? 'animate-pulse' : ''}`}
      aria-hidden="true"
    >
      <Show
        when={picture()}
        fallback={
          <Show when={thumb() && !isVideo()}>
            <Icon name="file" class="h-5 w-5 text-[var(--text-subtle)]" />
          </Show>
        }
      >
        {(ready) => <img src={ready().url} alt="" class="h-full w-full object-cover" />}
      </Show>
      <Show when={isVideo()}>
        <span class="pointer-events-none absolute inset-0 grid place-items-center">
          <span class="grid h-6 w-6 place-items-center rounded-full bg-black/65 text-white shadow-sm">
            <svg viewBox="0 0 24 24" width="13" height="13" fill="currentColor"><path d="M8 5.5v13l11-6.5z" /></svg>
          </span>
        </span>
      </Show>
    </span>
  )
}
