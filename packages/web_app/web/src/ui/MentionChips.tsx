import { For, Show, createMemo } from 'solid-js'

import { parseLook, parseShape, type CompanionLook, type CubbyShape } from '../lib/companionLooks'
import { companion } from '../lib/companion_state'
import { remoteChatNotice } from '../lib/connections'
import {
  mentionFragmentHref, mentionTooltip, parseMentionFragmentHref, splitMentionSegments,
  type DraftChip, type MentionKind, type MentionRef,
} from '../lib/mentions'
import { store } from '../lib/store'
import { CompanionAvatar } from './CompanionAvatar'
import { Icon } from './Icons'

const focusRing = 'outline-none focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-[var(--accent)]'

// ---- Icons ------------------------------------------------------------------

/// Crisp SVG/avatar type icon for companions, agent chats, and files.
export function MentionTypeIcon(props: {
  kind: MentionKind
  companionId?: string | null
  look?: string | null
  shape?: string | null
  color?: string | null
  class?: string
}) {
  const localCompanion = () =>
    props.kind === 'companion' && props.companionId
      ? companion.companions().find((row) => row.id === props.companionId)
      : undefined

  const avatarProps = createMemo(() => {
    if (props.kind !== 'companion') return null
    const row = localCompanion()
    if (row) return { look: row.look, shape: row.shape, color: row.color }
    if (props.look) {
      return {
        look: parseLook(props.look) as CompanionLook,
        shape: (props.shape ? parseShape(props.shape) : undefined) as CubbyShape | undefined,
        color: props.color ?? 'auto',
      }
    }
    return null
  })

  const sizeClass = () => props.class ?? 'h-4 w-4'

  return (
    <Show
      when={props.kind === 'companion'}
      fallback={
        <Icon
          name={props.kind === 'chat' ? 'chat' : 'file'}
          class={`${sizeClass()} shrink-0 text-[var(--text-muted)]`}
        />
      }
    >
      <Show
        when={avatarProps()}
        fallback={
          <svg class={`${sizeClass()} shrink-0 text-[var(--accent)]`} viewBox="0 0 24 24" aria-hidden="true">
            <path
              d="M12 3.5l2.2 5.3 5.3 2.2-5.3 2.2L12 18.5l-2.2-5.3L4.5 11l5.3-2.2z"
              fill="none"
              stroke="currentColor"
              stroke-width="1.7"
              stroke-linejoin="round"
            />
          </svg>
        }
      >
        {(avatar) => (
          <CompanionAvatar
            look={avatar().look}
            shape={avatar().shape}
            color={avatar().color}
            state="idle"
            class={sizeClass()}
            decorations={false}
          />
        )}
      </Show>
    </Show>
  )
}

// ---- Draft mention chips above composer -------------------------------------

/// Removable mention chips above the composer textarea. Each chip shows its
/// type icon, title, workspace/host subtitle, and a keyboard-accessible remove button.
export function MentionComposerChips(props: {
  chips: readonly DraftChip[]
  onRemove: (chip: DraftChip) => void
  class?: string
}) {
  let row: HTMLDivElement | undefined
  const remove = (chip: DraftChip, refocus: boolean) => {
    const prompt = row?.closest('form')?.querySelector('textarea')
    props.onRemove(chip)
    if (refocus) queueMicrotask(() => prompt?.focus())
  }
  return (
    <Show when={props.chips.length > 0}>
      <div
        ref={(node) => { row = node }}
        class={`mb-2 flex flex-wrap gap-1.5 ${props.class ?? ''}`}
        role="list"
        aria-label="Mentioned companions and chats"
      >
        <For each={props.chips}>
          {(chip) => {
            const detail = () => chip.subtitle || chip.ref.host || ''
            return (
              <div
                role="listitem"
                class="flex max-w-full min-w-0 items-center gap-1.5 rounded-[8px] border border-[var(--border-muted)] bg-[var(--panel-alt)] py-0.5 pr-0.5 pl-2 text-[12.5px]"
                onKeyDown={(event) => {
                  if ((event.key === 'Delete' || event.key === 'Backspace') && event.target instanceof HTMLButtonElement) {
                    event.preventDefault()
                    remove(chip, true)
                  }
                }}
              >
                <MentionTypeIcon
                  kind={chip.ref.kind}
                  companionId={chip.ref.companion_id}
                  look={chip.look}
                  shape={chip.shape}
                  color={chip.color}
                  class="h-4 w-4"
                />
                <span class="min-w-0 max-w-[16rem] truncate text-[var(--text)]" title={chip.ref.title}>
                  @{chip.ref.title}
                </span>
                <Show when={detail()}>
                  <span class="min-w-0 max-w-[10rem] shrink-0 truncate text-[11.5px] text-[var(--text-subtle)]" title={detail()}>
                    · {detail()}
                  </span>
                </Show>
                <button
                  type="button"
                  class={`grid h-5 w-5 shrink-0 cursor-pointer place-items-center rounded-full text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] ${focusRing}`}
                  aria-label={`Remove mention ${chip.ref.title}`}
                  title={`Remove @${chip.ref.title}`}
                  onClick={() => remove(chip, false)}
                >
                  <Icon name="close" class="h-3 w-3" />
                </button>
              </div>
            )
          }}
        </For>
      </div>
    </Show>
  )
}

// ---- Transcript navigation --------------------------------------------------

function isRemoteHost(host: string | null | undefined): boolean {
  if (!host || host === 'local') return false
  const localRt = store.localRuntimeId()
  if (localRt && host === localRt) return false
  return true
}

function remoteHostLabel(host: string): string {
  const match = store.connections()?.connections.find(
    (row) => row.runtime_id === host || row.profile_id === host || row.label === host,
  )
  if (match?.label) return match.label
  // An unpaired host's token is a bare runtime id: use the crew's name for it.
  const crew = companion.crewIndex().find((row) => row.host?.runtime_id === host)
  return crew?.host?.label || (/^[0-9a-f]{32}$/.test(host) ? 'another machine' : host)
}

/// Navigates to a companion or agent chat referenced by a mention token.
export async function navigateToMention(ref: MentionRef): Promise<void> {
  if (ref.kind === 'companion') {
    if (isRemoteHost(ref.host)) {
      store.setNotice(`${ref.title} is on ${remoteHostLabel(ref.host!)}. Open that host to view this companion.`)
      return
    }
    const findLocal = () =>
      companion.companions().find(
        (row) =>
          (ref.companion_id && row.id === ref.companion_id) ||
          (ref.thread_id && row.thread_id === ref.thread_id),
      )
    let match = findLocal()
    if (!match && !companion.snapshot()) {
      await companion.refresh()
      match = findLocal()
    }
    if (match) {
      await companion.openMain('companion', match.id)
      return
    }
    if (ref.thread_id && ref.workspace_id) {
      const opened = await store.openChat(ref.workspace_id, ref.thread_id)
      if (opened) {
        companion.closeMain()
        companion.close()
        return
      }
    }
    store.setNotice(`Companion "${ref.title}" is not available on this host.`)
    return
  }

  // Agent chat mention.
  const hasLocally = Boolean(
    store.threadsByWorkspace()[ref.workspace_id]?.some((row) => row.local_thread_id === ref.thread_id),
  )
  if (isRemoteHost(ref.host) && !hasLocally) {
    store.setNotice(remoteChatNotice(remoteHostLabel(ref.host!)))
    return
  }
  const opened = await store.openChat(ref.workspace_id, ref.thread_id)
  if (opened) {
    companion.closeMain()
    companion.close()
  }
}

/// Delegated click handler for `#verde-mention=...` links in sanitized Markdown.
export function handleMentionLinkClick(event: MouseEvent): boolean {
  const target = event.target as HTMLElement | null
  const anchor = target?.closest?.('a')
  if (!anchor || event.defaultPrevented || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) {
    return false
  }
  const ref = parseMentionFragmentHref(anchor.getAttribute('href'), anchor.textContent ?? '')
  if (!ref) return false
  event.preventDefault()
  void navigateToMention(ref)
  return true
}

// ---- Inline selectable text with clickable mentions -------------------------

/// Renders plain transcript text (user / companion / agent messages) with parsed
/// `@[Title](...)` tokens as inline clickable mention links while keeping all text selectable.
export function MentionAwareText(props: { text: string; class: string }) {
  const segments = createMemo(() => splitMentionSegments(props.text))
  const hasMentions = () => segments().some((seg) => seg.kind === 'mention')
  return (
    <Show when={hasMentions()} fallback={<div class={props.class}>{props.text}</div>}>
      <div class={props.class}>
        <For each={segments()}>
          {(segment) =>
            segment.kind === 'text' ? (
              segment.text
            ) : (
              <a
                href={mentionFragmentHref(segment.ref)}
                class={`mention-link mention-link-${segment.ref.kind} ${focusRing}`}
                title={mentionTooltip(segment.ref)}
                onClick={(event) => {
                  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
                  event.preventDefault()
                  void navigateToMention(segment.ref)
                }}
              >
                @{segment.ref.title}
              </a>
            )
          }
        </For>
      </div>
    </Show>
  )
}
