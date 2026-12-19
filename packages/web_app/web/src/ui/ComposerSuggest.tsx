import { For, Show, createEffect, createMemo, createSignal, createUniqueId, onCleanup, onMount } from 'solid-js'
import {
  acceptSlashCommand, slashTokenAtCaret,
  type ComposerReplacement, type FileMatch, type SlashCommand,
} from '../lib/composer_commands'
import { companion } from '../lib/companion_state'
import {
  COMPANIONS_WORKSPACE_ID, detectTrigger, mentionRefFromRankedItem, remoteMentionCatalog,
  replaceTriggerInDraft, searchAndRank,
  type ChatCandidate, type CompanionCandidate, type DraftChip, type MentionKind,
} from '../lib/mentions'
import { store } from '../lib/store'
import { parseUsageSummary } from '../lib/usage'
import type { LivePane } from '../lib/types'
import { MentionTypeIcon } from './MentionChips'
import { UsageCard } from './UsageCard'

export interface ComposerSuggestControls {
  keydown: (event: KeyboardEvent) => boolean
  close: () => void
  expanded: () => boolean
  activeId: () => string | undefined
  listId: string
}

export interface ComposerSuggestAccept extends ComposerReplacement {
  chip?: DraftChip
}

function isSafeRelativeFilePath(relativePath: string): boolean {
  if (!relativePath) return false
  if (/[\r\n\0\\]/.test(relativePath)) return false
  if (relativePath.startsWith('/') || /^[a-z]:/i.test(relativePath)) return false
  return !relativePath.split('/').some((part) => part === '..' || !part)
}

const GROUP_LABEL: Record<MentionKind, string> = {
  companion: 'Companions',
  chat: 'Chats',
  file: 'Files',
}

/** Suggestions never take ownership of the native textarea or IME selection. */
export function ComposerSuggest(props: {
  pane?: LivePane | null
  draft: string
  caret: number
  composing: boolean
  allowSlash?: boolean
  accept: (result: ComposerSuggestAccept) => void
  controls: (controls: ComposerSuggestControls) => void
}) {
  const id = createUniqueId()
  const [maxHeight, setMaxHeight] = createSignal(260)
  const [remoteVersion, setRemoteVersion] = createSignal(0)

  onMount(() => {
    const viewport = window.visualViewport
    const measure = () => setMaxHeight(Math.max(80, Math.min(320, (viewport?.height ?? window.innerHeight) * 0.38)))
    measure()
    viewport?.addEventListener('resize', measure)
    window.addEventListener('resize', measure)
    const unsubscribe = remoteMentionCatalog.subscribe(() => setRemoteVersion((v) => v + 1))
    onCleanup(() => {
      viewport?.removeEventListener('resize', measure)
      window.removeEventListener('resize', measure)
      unsubscribe()
    })
  })

  const [commands, setCommands] = createSignal<SlashCommand[]>([])
  const [files, setFiles] = createSignal<FileMatch[]>([])
  const [busy, setBusy] = createSignal(false)
  const [message, setMessage] = createSignal('')
  const [selected, setSelected] = createSignal(0)
  const [dismissed, setDismissed] = createSignal(false)

  const slashToken = createMemo(() => {
    if (props.composing || props.allowSlash === false || !props.pane) return null
    return slashTokenAtCaret(props.draft, props.caret)
  })
  const mentionTrigger = createMemo(() => {
    if (props.composing || slashToken()) return null
    return detectTrigger(props.draft, props.caret)
  })
  const slash = () => Boolean(slashToken())
  const active = () => Boolean(slashToken() || mentionTrigger())

  type Option = {
    key: string
    title: string
    detail: string
    badge?: string
    kind?: MentionKind
    companionId?: string | null
    look?: string | null
    shape?: string | null
    color?: string | null
    accept: () => ComposerSuggestAccept | null
  }

  const mentionOptions = createMemo<Option[]>(() => {
    const trigger = mentionTrigger()
    if (!trigger) return []
    // Subscribe to remote catalog refreshes.
    void remoteVersion()
    const remote = remoteMentionCatalog.snapshot()

    const pane = props.pane
    const activeProfile = pane ? store.connectionFor(pane) : 'local'
    const activeHostId = activeProfile || 'local'
    const catalogConns = store.connections()?.connections ?? []
    const localRuntimeId = store.localRuntimeId()
    const activeHostRuntimeId = activeHostId === 'local'
      ? localRuntimeId
      : (catalogConns.find((row) => row.profile_id === activeHostId)?.runtime_id ?? pane?.runtime_id ?? null)
    const activeWorkspaceId = pane ? store.owningWorkspaceId(pane) : null
    const activeThreadId = pane?.thread_id ?? null

    const hasRemoteHosts = remote.hostCount > 0 || catalogConns.some((c) => c.profile_id !== 'local')
    const threadsMap = store.threadsByWorkspace()
    const compThreads = threadsMap[COMPANIONS_WORKSPACE_ID] ?? []

    // Local companions with last_active_ms from their thread or updated_at_ms.
    const localCompanions: CompanionCandidate[] = companion.companions().map((c) => {
      const thread = c.thread_id
        ? (compThreads.find((t) => t.local_thread_id === c.thread_id) ??
            threadsMap[c.workspace_id]?.find((t) => t.local_thread_id === c.thread_id))
        : undefined
      const lastActive = Math.max(c.updated_at_ms || 0, typeof thread?.last_activity_at === 'number' ? thread.last_activity_at : 0)
      return {
        id: c.id,
        title: c.name,
        workspace_id: c.workspace_id || COMPANIONS_WORKSPACE_ID,
        thread_id: c.thread_id,
        host_id: 'local',
        host_runtime_id: localRuntimeId,
        host_label: hasRemoteHosts ? 'Local' : '',
        look: c.look,
        shape: c.shape,
        color: c.color,
        last_active_ms: lastActive,
        online: store.connected(),
      }
    })

    // Local agent chats across all user workspaces (deduped against remote catalog).
    const seenChats = new Set<string>()
    const allChats: ChatCandidate[] = []
    for (const ws of store.workspaces()) {
      if (ws.archived || ws.workspace_id === COMPANIONS_WORKSPACE_ID) continue
      const wsThreads = threadsMap[ws.workspace_id] ?? ws.threads ?? []
      for (const t of wsThreads) {
        const profile = t.profile_id && t.profile_id !== 'local' ? t.profile_id : 'local'
        const conn = profile !== 'local' ? catalogConns.find((row) => row.profile_id === profile) : undefined
        const runtimeId = profile === 'local' ? localRuntimeId : (conn?.runtime_id ?? t.runtime_id ?? null)
        const hostLabel = profile === 'local' ? (hasRemoteHosts ? 'Local' : '') : (conn?.label ?? profile)
        const dedupKey = `${runtimeId ?? profile}\u0000${ws.workspace_id}\u0000${t.local_thread_id}`
        if (seenChats.has(dedupKey)) continue
        seenChats.add(dedupKey)
        allChats.push({
          workspace_id: ws.workspace_id,
          workspace_label: ws.label || ws.workspace_id,
          thread_id: t.local_thread_id,
          title: t.title || 'New chat',
          host_id: profile,
          host_runtime_id: runtimeId,
          host_label: hostLabel,
          last_active_ms: typeof t.last_activity_at === 'number' ? t.last_activity_at : 0,
          archived: Boolean(t.archived),
          committed: t.committed !== false,
        })
      }
    }
    for (const remoteChat of remote.chats) {
      const dedupKey = `${remoteChat.host_runtime_id ?? remoteChat.host_id ?? ''}\u0000${remoteChat.workspace_id}\u0000${remoteChat.thread_id}`
      if (seenChats.has(dedupKey)) continue
      seenChats.add(dedupKey)
      allChats.push(remoteChat)
    }

    const ranked = searchAndRank({
      query: trigger.query,
      active_host_id: activeHostId,
      active_host_runtime_id: activeHostRuntimeId,
      active_workspace_id: activeWorkspaceId,
      active_thread_id: activeThreadId,
      show_host_labels: hasRemoteHosts,
      companions: [...localCompanions, ...remote.companions],
      chats: allChats,
      files: files().map((f) => ({ path: f.path, relative_path: f.path, file_name: f.file_name, score: 0 })),
    })

    return ranked.map((item) => {
      if (item.kind === 'file') {
        const path = item.path ?? ''
        return {
          key: `file:${path}`,
          title: item.title,
          detail: item.subtitle,
          kind: 'file' as const,
          accept: () => {
            if (!isSafeRelativeFilePath(path)) return null
            return replaceTriggerInDraft(props.draft, trigger, `@${path}`)
          },
        }
      }
      const ref = mentionRefFromRankedItem(item)
      return {
        key: `${item.kind}:${item.host ?? 'local'}:${item.companion_id ?? ''}:${item.workspace_id ?? ''}:${item.thread_id ?? ''}`,
        title: item.title,
        detail: item.subtitle,
        kind: item.kind,
        companionId: item.companion_id,
        look: item.look,
        shape: item.shape,
        color: item.color,
        accept: () => {
          if (!ref) return null
          const replaced = replaceTriggerInDraft(props.draft, trigger, item.placeholder)
          const chip: DraftChip = {
            placeholder: item.placeholder,
            ref,
            subtitle: item.subtitle,
            look: item.look,
            shape: item.shape,
            color: item.color,
          }
          return { ...replaced, chip }
        },
      }
    })
  })

  const slashOptions = createMemo<Option[]>(() => {
    const token = slashToken()
    if (!token) return []
    const needle = token.query.toLowerCase()
    return commands()
      .filter((command) => command.name.slice(1).toLowerCase().includes(needle))
      .map((command) => ({
        key: command.name,
        title: command.name,
        detail: command.summary,
        badge: command.availability && command.availability !== 'available' ? command.availability : undefined,
        accept: () => acceptSlashCommand(props.draft, props.caret, command.name),
      }))
  })

  const options = createMemo<Option[]>(() => (slash() ? slashOptions() : mentionOptions()))

  createEffect(() => {
    const len = options().length
    if (len === 0) setSelected(0)
    else if (selected() >= len) setSelected(0)
  })

  let generation = 0
  createEffect(() => {
    const currentSlash = slashToken()
    const currentMention = mentionTrigger()
    const request = ++generation
    setDismissed(false)
    setSelected(0)
    setCommands([])
    setMessage('')
    // Keep the previous file list while the next query loads to avoid flicker.
    if (!currentMention) setFiles([])
    if (!currentSlash && !currentMention) {
      setBusy(false)
      return
    }
    const pane = props.pane
    const abort = new AbortController()
    if (currentMention) {
      // Refresh paired remote hosts' companions/chats in the background (owner sessions).
      void remoteMentionCatalog.refresh(store.connections()?.connections)
    }
    const canSearchFiles = Boolean(
      currentMention &&
      pane &&
      store.owningWorkspaceId(pane) &&
      store.owningWorkspaceId(pane) !== COMPANIONS_WORKSPACE_ID,
    )
    if (!currentSlash && !canSearchFiles) {
      setFiles([])
      setBusy(false)
      return
    }
    setBusy(true)
    const timer = setTimeout(async () => {
      try {
        if (currentSlash && pane) {
          const result = await store.listSlashCommands(pane)
          if (generation !== request) return
          setCommands(result ?? [])
          if (!result) setMessage('Slash commands are unavailable for this chat. See the status below.')
        } else if (currentMention && pane && canSearchFiles) {
          const result = await store.searchFiles(pane, currentMention.query, abort.signal)
          if (generation !== request) return
          if (result.status === 'ok') setFiles(result.files)
          else if (result.status === 'error') setFiles([])
        }
      } finally {
        if (generation === request) setBusy(false)
      }
    }, 100)
    onCleanup(() => {
      clearTimeout(timer)
      abort.abort()
    })
  })

  const expanded = () => active() && !dismissed()
  const accept = (option: Option) => {
    const result = option.accept()
    if (result) props.accept(result)
    setDismissed(true)
  }
  const close = () => setDismissed(true)
  const keydown = (event: KeyboardEvent) => {
    if (!expanded() || props.composing || event.isComposing || event.keyCode === 229) return false
    if (event.key === 'Escape') {
      event.preventDefault()
      close()
      return true
    }
    if (!options().length) return false
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      event.preventDefault()
      setSelected((index) => (index + (event.key === 'ArrowDown' ? 1 : -1) + options().length) % options().length)
      document.getElementById(`${id}-${selected()}`)?.scrollIntoView({ block: 'nearest' })
      return true
    }
    if ((event.key === 'Enter' || event.key === 'Tab') && !event.shiftKey) {
      event.preventDefault()
      accept(options()[selected()]!)
      return true
    }
    return false
  }
  props.controls({
    keydown,
    close,
    expanded,
    activeId: () => (expanded() && options().length ? `${id}-${selected()}` : undefined),
    listId: id,
  })

  const heading = () => (slash() ? 'Commands' : 'Mention')

  return (
    <Show when={expanded()}>
      <div
        class="composer-suggest"
        style={{ 'max-height': `${maxHeight()}px` }}
        aria-label={slash() ? 'Slash command suggestions' : 'Mention suggestions'}
      >
        <div class="composer-surface-heading">
          <strong>{heading()}</strong>
          <button
            type="button"
            class="cursor-pointer"
            onPointerDown={(event) => event.preventDefault()}
            onClick={close}
            aria-label="Dismiss suggestions"
          >
            ×
          </button>
        </div>
        <Show when={busy() && !options().length}>
          <p class="composer-detail" role="status">Loading…</p>
        </Show>
        <Show when={message()}>
          <p class="composer-detail" role="status">{message()}</p>
        </Show>
        <Show when={!busy() && !message() && !options().length}>
          <p class="composer-detail">{slash() ? 'No matching commands.' : 'No matching companions, chats, or files.'}</p>
        </Show>
        <div id={id} role="listbox" aria-label={slash() ? 'Commands' : 'Mentions'}>
          <For each={options()}>
            {(option, index) => {
              const showGroupHeader = () =>
                Boolean(option.kind) &&
                (index() === 0 || options()[index() - 1]?.kind !== option.kind)
              return (
                <>
                  <Show when={showGroupHeader()}>
                    <p class="composer-suggest-group" role="presentation">{GROUP_LABEL[option.kind!]}</p>
                  </Show>
                  <button
                    type="button"
                    role="option"
                    id={`${id}-${index()}`}
                    aria-selected={selected() === index()}
                    class="composer-suggestion cursor-pointer"
                    onPointerDown={(event) => event.preventDefault()}
                    onMouseEnter={() => setSelected(index())}
                    onClick={() => accept(option)}
                  >
                    <div class="flex min-w-0 w-full items-center gap-2">
                      <Show when={option.kind}>
                        {(kind) => (
                          <MentionTypeIcon
                            kind={kind()}
                            companionId={option.companionId}
                            look={option.look}
                            shape={option.shape}
                            color={option.color}
                            class="h-4 w-4"
                          />
                        )}
                      </Show>
                      <strong class="min-w-0 flex-1 truncate">
                        {option.title}
                        <Show when={option.badge}>
                          <small> · {option.badge}</small>
                        </Show>
                      </strong>
                      <Show when={option.detail}>
                        <span class="max-w-[45%] shrink-0 truncate text-right">{option.detail}</span>
                      </Show>
                    </div>
                  </button>
                </>
              )
            }}
          </For>
        </div>
      </div>
    </Show>
  )
}

export function ComposerCommandStatus(props: { pane: LivePane }) {
  const state = () => store.slashCommandState(props.pane)
  const [seconds, setSeconds] = createSignal(0)
  const [dismissed, setDismissed] = createSignal(false)
  createEffect(() => {
    const pending = state().pending
    setDismissed(false)
    setSeconds(0)
    if (!pending) return
    const started = Date.now()
    const timer = setInterval(() => setSeconds(Math.floor((Date.now() - started) / 1000)), 1000)
    onCleanup(() => clearInterval(timer))
  })
  const usage = () => {
    const parsed = parseUsageSummary(state().result?.transcript_title ?? undefined, state().result?.transcript_body ?? '')
    return parsed && (parsed.limits.length || parsed.stats.length || parsed.recent.length) ? parsed : null
  }
  return (
    <Show when={state().pending || (!dismissed() && state().result?.transcript_body)}>
      <div class="composer-command-status composer-surface">
        <Show
          when={state().pending}
          fallback={
            <>
              <button
                type="button"
                class="composer-result-dismiss"
                onClick={() => setDismissed(true)}
                aria-label="Dismiss command result"
              >
                ×
              </button>
              <Show
                when={usage()}
                fallback={
                  <>
                    <strong>{state().result?.transcript_title ?? 'Command result'}</strong>
                    <pre>{state().result?.transcript_body}</pre>
                  </>
                }
              >
                {(value) => <UsageCard usage={value()} />}
              </Show>
            </>
          }
        >
          <p role="status">Running slash command… <span>{seconds()}s</span></p>
        </Show>
      </div>
    </Show>
  )
}
