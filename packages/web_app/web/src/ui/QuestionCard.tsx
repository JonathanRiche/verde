import { For, Show, createEffect, createMemo, createResource, createSignal, createUniqueId, on } from 'solid-js'

import { relativeTime } from '../lib/companion_r2'
import { companion } from '../lib/companion_state'
import { questions } from '../lib/question_state'
import {
  ACTIONS, actionLabel, answerSummary, answeredLabel, belongsTo, cardAnswers, cardKey, contextThread, inputTooLong, listQuestions, offers, questionPlace,
  rememberScope, showPrompt, type Question, type QuestionAction, type QuestionCard,
} from '../lib/questions'
import { store } from '../lib/store'
import type { LivePane } from '../lib/types'
import { revealTranscriptMessage } from './CompanionRules'

/// "Needs you" question cards (`ask_user`, `chat.question.*`): the open form
/// with Submit and its secondary actions, the collapsed answered row, and the
/// chat's question dock (desktop `needs_you_view.zig` `renderInline`).

const BUTTON = 'min-h-[32px] rounded-[7px] border border-[var(--border-muted)] px-2.5 text-[12.5px] hover:bg-[var(--accent-hover)] disabled:cursor-default disabled:opacity-40'
const PRIMARY = 'min-h-[32px] rounded-[7px] bg-[var(--accent)] px-3 text-[12.5px] font-medium text-black disabled:cursor-default disabled:opacity-40'
const TEXT = 'select-text cursor-text'

/// "Open chat": the conversation holding the card, scrolled to the
/// message that asked. A companion card never falls back to a crew chat.
export async function showQuestionDetails(card: QuestionCard): Promise<void> {
  // This client shows only its own machine's chats; say where to look.
  if (card.runtime_id) {
    await store.openChat(card.workspace_id, contextThread(card), { runtime_id: card.runtime_id, label: card.host_label ?? '' })
    return
  }
  const unavailable = () => {
    store.setNotice('That conversation is no longer available.')
    void questions.refresh()
  }
  let thread = card.thread_id
  if (card.companion_id || card.companion_thread_id) {
    const owner = companion.companions().find((row) => (card.companion_id ? row.id === card.companion_id : row.thread_id === card.companion_thread_id))
    if (!owner?.thread_id || (card.companion_thread_id && owner.thread_id !== card.companion_thread_id)) return unavailable()
    await companion.openMain('companion', owner.id)
    questions.requestDetails(owner.id)
    thread = owner.thread_id
  } else {
    if (!await store.openChat(card.workspace_id, card.thread_id)) return
    companion.closeMain()
  }
  if (card.context_message_id && !await revealTranscriptMessage(thread, card.context_message_id)) {
    store.setNotice('Opened the conversation. That message is no longer in it.')
  }
}

/// Ages are coarse, so one slow clock serves every card.
const [now, setNow] = createSignal(Date.now())
if (typeof window !== 'undefined') window.setInterval(() => setNow(Date.now()), 30_000)

/// "Moss · Shovel Builder · Level design · 5m ago", plus the machine's name.
function QuestionOrigin(props: { card: QuestionCard; owner?: boolean }) {
  const place = () => questionPlace(props.card, props.card.runtime_id || props.card.companion_id ? {} : {
    workspace: store.workspaces().find((row) => row.workspace_id === props.card.workspace_id)?.label,
    chat: store.chatTitle(props.card.workspace_id, contextThread(props.card)),
  })
  const host = () => props.card.host_label ||
    (props.card.source?.runtime_id ? store.remoteHostName({ runtime_id: props.card.source.runtime_id, label: '' }) : null) || ''
  const parts = () => [props.owner ? props.card.companion_name : '', place()].filter(Boolean).join(' · ')
  return (
    <Show when={parts() || host() || props.card.created_at_ms > 0}>
      <div class={`flex flex-wrap items-center gap-x-1.5 gap-y-0.5 text-[11.5px] text-[var(--text-muted)] ${TEXT}`}>
        <Show when={parts()}><span class="min-w-0 break-words">{parts()}</span></Show>
        <Show when={props.card.created_at_ms > 0}>
          <time class="text-[var(--text-subtle)]" dateTime={new Date(props.card.created_at_ms).toISOString()} title={new Date(props.card.created_at_ms).toLocaleString()}>
            {parts() ? '· ' : ''}{relativeTime(props.card.created_at_ms, now())}
          </time>
        </Show>
        <Show when={host()}>
          <span class="rounded-[5px] bg-[var(--panel-alt)] px-1.5 py-px text-[11px]">on {host()}</span>
        </Show>
      </div>
    </Show>
  )
}

/// "Let Moss decide", once a preference can be remembered with it. The box
/// starts empty every time: this decision is given away, no future one.
function DelegateConfirm(props: { card: QuestionCard; disabled: boolean; onClose: () => void }) {
  const [remember, setRemember] = createSignal(false)
  const preview_id = createUniqueId()
  let box: HTMLInputElement | undefined
  queueMicrotask(() => box?.focus())
  // A new scope is a new question; an earlier tick does not answer it.
  createEffect(on(() => JSON.stringify(props.card.remember), () => setRemember(false), { defer: true }))
  const confirm = async () => {
    const offer = props.card.remember
    if (!await questions.reply(props.card, { action: 'delegate', remember: remember() && offer ? rememberScope(offer) : null })) setRemember(false)
  }
  return (
    <div
      role="dialog"
      aria-label={actionLabel('delegate', props.card.companion_name)}
      class="flex flex-col gap-2 rounded-[8px] border border-[var(--border-muted)] bg-[var(--chat-black)] p-2.5"
      onKeyDown={(event) => {
        if (event.key !== 'Escape') return
        event.preventDefault()
        event.stopPropagation()
        props.onClose()
      }}
    >
      <label class="flex min-h-[32px] cursor-pointer items-start gap-2.5 rounded-[7px] px-1.5 py-1 hover:bg-[var(--accent-hover)]">
        <input
          ref={(node) => { box = node }}
          type="checkbox"
          class="mt-[3px] h-3.5 w-3.5 shrink-0 cursor-pointer accent-[var(--accent)] disabled:cursor-default"
          checked={remember()}
          disabled={props.disabled}
          aria-describedby={preview_id}
          onChange={(event) => setRemember(event.currentTarget.checked)}
        />
        <span class="min-w-0 flex-1">Remember for similar decisions</span>
      </label>
      <p id={preview_id} class={`px-1.5 text-[12px] text-[var(--text-muted)] ${TEXT}`}>{props.card.remember?.preview}</p>
      <div class="flex flex-wrap gap-1.5">
        <button type="button" class={PRIMARY} disabled={props.disabled} onClick={() => void confirm()}>{actionLabel('delegate', props.card.companion_name)}</button>
        <button type="button" class={BUTTON} onClick={() => props.onClose()}>Cancel</button>
      </div>
    </div>
  )
}

/// An open question card. `details` says where it came from and adds "Open
/// chat" (both omitted inside that conversation); `owner` names its companion.
export function QuestionCardView(props: { card: QuestionCard; owner?: boolean; details?: boolean }) {
  const key = () => cardKey(props.card)
  const sending = () => questions.sending().has(key())
  const failed = () => questions.failed()[key()]
  const stale = () => questions.isStale(props.card)
  const blocked = () => sending() || stale()
  const [incomplete, setIncomplete] = createSignal(false)
  const [confirming, setConfirming] = createSignal(false)
  const answers = createMemo(() => cardAnswers(props.card, questions.drafts()[key()]))
  let delegate: HTMLButtonElement | undefined
  const submit = () => {
    if (blocked()) return
    const ready = answers()
    setIncomplete(!ready)
    if (ready) void questions.reply(props.card, { answers: ready })
  }
  const actions = () => ACTIONS.filter((action) => offers(props.card, action))
  // Only hosts that keep preferences send an offer; this one also says so.
  const offersRemember = () => Boolean(props.card.remember) && (Boolean(props.card.runtime_id) || questions.delegation() === true)
  const act = (action: QuestionAction) => {
    if (action === 'delegate' && offersRemember()) setConfirming((open) => !open)
    else void questions.reply(props.card, { action })
  }
  const heading = () => props.card.title || 'Needs your input'
  return (
    <section
      class="companion-ui flex flex-col gap-2.5 rounded-[10px] border border-[color-mix(in_srgb,var(--warning)_55%,var(--border-muted))] bg-[var(--assistant-card,var(--panel))] p-3 text-[13px]"
      aria-label={`Question: ${heading()}`}
      aria-busy={sending()}
      data-question-id={props.card.id}
      data-question-key={key()}
      tabindex={-1}
    >
      <div class="flex flex-col gap-1">
        <Show when={props.details}><QuestionOrigin card={props.card} owner={props.owner} /></Show>
        <h3 class={`text-[14px] font-semibold ${TEXT}`}>{heading()}</h3>
        <Show when={props.card.ask && props.card.ask !== props.card.title}>
          <p class={`whitespace-pre-wrap text-[13.5px] ${TEXT}`}>{props.card.ask}</p>
        </Show>
        <Show when={props.card.why}>
          <p class={`text-[12.5px] text-[var(--text-muted)] ${TEXT}`}><span class="font-medium text-[var(--warning)]">Why · </span>{props.card.why}</p>
        </Show>
      </div>
      <For each={props.card.questions}>
        {(q, index) => (
          <>
            <Show when={index() > 0}><div class="h-px bg-[var(--border-muted)]" role="presentation" /></Show>
            <QuestionField card={props.card} question={q} disabled={sending()} onSubmit={submit} />
          </>
        )}
      </For>
      <Show when={incomplete() && !answers()}>
        <p class={`text-[12.5px] text-[var(--warning)] ${TEXT}`} role="status">Please answer each question before sending.</p>
      </Show>
      <Show when={failed()}>
        {(message) => <p class={`text-[12.5px] text-[var(--danger)] ${TEXT}`} role="alert">{message()}</p>}
      </Show>
      <Show when={stale()}>
        <p class={`text-[12px] text-[var(--warning)] ${TEXT}`} role="status">{props.card.host_label ? `Can't reach ${props.card.host_label}.` : 'Reconnecting.'} This may be out of date. Your answers are kept here.</p>
      </Show>
      {/* One wrapping row, like Android's FlowRow and the desktop action row. */}
      <div class="flex flex-wrap items-center gap-1.5">
        <button type="button" class={PRIMARY} disabled={blocked()} onClick={submit}>{sending() ? 'Sending…' : 'Submit'}</button>
        <For each={actions()}>
          {(action) => (
            <button
              ref={(node) => { if (action === 'delegate') delegate = node }}
              type="button"
              class={BUTTON}
              disabled={blocked()}
              aria-expanded={action === 'delegate' && offersRemember() ? confirming() : undefined}
              aria-haspopup={action === 'delegate' && offersRemember() ? 'dialog' : undefined}
              onClick={() => act(action)}
            >
              {actionLabel(action, props.card.companion_name)}
            </button>
          )}
        </For>
        <Show when={props.details}>
          <button type="button" class={BUTTON} onClick={() => void showQuestionDetails(props.card)}>Open chat</button>
        </Show>
      </div>
      <Show when={confirming() && offersRemember()}>
        <DelegateConfirm card={props.card} disabled={blocked()} onClose={() => { setConfirming(false); delegate?.focus() }} />
      </Show>
    </section>
  )
}

/// One question's controls: radio buttons (single, yes/no) or checkboxes
/// (multi), "Other" with its text where allowed, or a text answer. Native
/// inputs give arrow keys within a radio group and Space to toggle; digits
/// 1–9 (0 for the tenth) pick options like desktop and Android.
function QuestionField(props: { card: QuestionCard; question: Question; disabled: boolean; onSubmit: () => void }) {
  const name = createUniqueId()
  const q = () => props.question
  const draft = () => questions.draft(props.card, q())
  const multi = () => q().kind === 'multi'
  const prompt = () => showPrompt(props.card, q())
  let input: HTMLTextAreaElement | undefined
  const pick = (option: string | null) => {
    questions.pick(props.card, q(), option)
    if (option === null && draft().other) queueMicrotask(() => input?.focus())
  }
  const onKeyDown = (event: KeyboardEvent) => {
    if (props.disabled || event.ctrlKey || event.metaKey || event.altKey || q().kind === 'text') return
    const target = event.target as HTMLElement
    if (target.tagName === 'TEXTAREA') return
    if (event.key === 'Enter' && target.tagName === 'INPUT') {
      event.preventDefault()
      props.onSubmit()
      return
    }
    if (!/^[0-9]$/.test(event.key)) return
    const index = event.key === '0' ? 9 : Number(event.key) - 1
    const option = q().options[index]
    if (!option) return
    event.preventDefault()
    pick(option.id)
    target.closest('fieldset')?.querySelector<HTMLInputElement>(`input[value="${CSS.escape(option.id)}"]`)?.focus()
  }
  const row = 'flex min-h-[32px] cursor-pointer items-start gap-2.5 rounded-[7px] px-1.5 py-1 hover:bg-[var(--accent-hover)]'
  const box = 'mt-[3px] h-3.5 w-3.5 shrink-0 cursor-pointer accent-[var(--accent)] disabled:cursor-default'
  return (
    <fieldset class="flex min-w-0 flex-col gap-1" disabled={props.disabled} aria-label={prompt() ? undefined : q().question || props.card.ask || props.card.title} onKeyDown={onKeyDown}>
      <Show when={prompt()}>
        <legend class={`mb-1 text-[13.5px] font-medium ${TEXT}`}>{q().question}</legend>
      </Show>
      <Show when={multi()}><p class="text-[11.5px] text-[var(--text-muted)]">Select all that apply</p></Show>
      <Show when={q().kind !== 'text'}>
        <For each={q().options}>
          {(option, index) => (
            <label class={row}>
              <input
                type={multi() ? 'checkbox' : 'radio'}
                name={name}
                value={option.id}
                class={box}
                checked={draft().selected.includes(option.id)}
                onChange={() => pick(option.id)}
              />
              <span class="min-w-0 flex-1">
                <span class="flex flex-wrap items-center gap-1.5">
                  <span>{option.label}</span>
                  <Show when={option.recommended}>
                    <span class="rounded-[5px] bg-[color-mix(in_srgb,var(--accent)_18%,transparent)] px-1.5 py-px text-[10.5px] font-medium text-[var(--accent)]">Recommended</span>
                  </Show>
                  <Show when={index() < 10}><span class="text-[10.5px] text-[var(--text-subtle)]" aria-hidden="true">{(index() + 1) % 10}</span></Show>
                </span>
                <Show when={option.description}><span class="block text-[12px] text-[var(--text-muted)]">{option.description}</span></Show>
              </span>
            </label>
          )}
        </For>
        <Show when={q().allow_other}>
          <label class={row}>
            <input type={multi() ? 'checkbox' : 'radio'} name={name} value="" class={box} checked={draft().other} onChange={() => pick(null)} />
            <span class="min-w-0 flex-1">Other…</span>
          </label>
        </Show>
      </Show>
      <Show when={q().kind === 'text' || draft().other}>
        <textarea
          ref={(node) => { input = node }}
          rows={2}
          class="mt-1 min-h-[52px] w-full cursor-text rounded-[7px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2.5 py-1.5 text-[13px] [resize:vertical] focus:border-[var(--accent)] focus:outline-none"
          placeholder={q().kind === 'text' ? 'Type your answer' : 'Describe your answer'}
          aria-label={q().kind === 'text' ? (q().question || 'Your answer') : `Other answer for ${q().question || props.card.title}`}
          aria-invalid={inputTooLong(draft())}
          value={draft().input}
          onInput={(event) => questions.setDraft(props.card, q(), { ...draft(), input: event.currentTarget.value })}
          onKeyDown={(event) => {
            if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
              event.preventDefault()
              props.onSubmit()
            }
          }}
        />
        <Show when={inputTooLong(draft())}>
          <p class={`text-[12px] text-[var(--danger)] ${TEXT}`} role="alert">Shorten your answer to 1,600 bytes or less.</p>
        </Show>
      </Show>
    </fieldset>
  )
}

/// An answered card, collapsed to one line; expanding shows each question
/// and its answer (iOS DisclosureGroup, Android `ResolvedQuestion`).
export function AnsweredQuestion(props: { card: QuestionCard }) {
  const line = () => `${props.card.title || 'Answered'} · ${answeredLabel(props.card)}: ${answerSummary(props.card) || 'Resolved'}`
  return (
    <details class="companion-ui group rounded-[8px] text-[12.5px]">
      <summary class="flex min-h-[28px] cursor-pointer list-none items-center gap-1.5 rounded-[7px] px-1.5 text-[var(--text-muted)] hover:bg-[var(--accent-hover)] [&::-webkit-details-marker]:hidden">
        <span aria-hidden="true" class="text-[var(--accent)]">✓</span>
        <span class="min-w-0 flex-1 truncate">{line()}</span>
        <span aria-hidden="true" class="text-[var(--text-subtle)] transition-transform group-open:rotate-90">›</span>
      </summary>
      <dl class={`mt-1 flex flex-col gap-1.5 px-1.5 pb-1 ${TEXT}`}>
        <For each={props.card.questions}>
          {(q) => {
            const answer = () => answerSummary({ ...props.card, questions: [q] })
            return (
              <div>
                <dt class="font-medium">{q.question || props.card.ask || props.card.title}</dt>
                <dd class="whitespace-pre-wrap text-[var(--text-muted)]">{answer() || '—'}</dd>
              </div>
            )
          }}
        </For>
      </dl>
    </details>
  )
}

/// The chat's open questions and its answered ones above the composer
/// (desktop `renderInline`). History is read only for the active chat.
export function QuestionDock(props: { pane: LivePane; active: boolean }) {
  const thread = () => props.pane.thread_id ?? ''
  const open = createMemo(() => (thread() ? questions.forThread(props.pane.workspace_id, thread()) : []))
  const [expanded, setExpanded] = createSignal(false)
  // Re-read when this chat's open set changes, including remote answers.
  const [history] = createResource(
    () => (props.active && thread() && questions.supported()
      ? { thread: thread(), workspace: props.pane.workspace_id, rev: questions.historyRevision(), open: open().map((card) => card.id).join(','), changes: store.companionsRevision() }
      : null),
    async (key) => {
      const read = await listQuestions((method, params) => store.workspaceCall(method, params), key.thread)
      return read.status === 'ok' ? read.cards.filter((card) => card.status === 'resolved' && belongsTo(card, key.workspace, key.thread)) : []
    },
  )
  // The transcript shows a decided card where it was delegated.
  createEffect(() => {
    const rows = history.latest
    if (props.active && rows && thread()) questions.rememberHistory(thread(), rows)
  })
  const answered = () => (props.active ? history.latest ?? [] : [])
  const latest = () => answered().at(-1)
  return (
    <Show when={open().length > 0 || answered().length > 0}>
      <div class="flex max-h-[58%] min-h-0 shrink flex-col px-3 pb-2 lg:px-5">
        <div class="mx-auto flex min-h-0 w-full max-w-[900px] flex-col gap-2 overflow-y-auto scrollbar-thin">
          <For each={open()}>{(card) => <QuestionCardView card={card} />}</For>
          <Show when={answered().length > 0}>
            <div class="companion-ui flex min-w-0 items-center gap-2 text-[12px]">
              <button
                type="button"
                class="shrink-0 rounded-[7px] border border-[var(--border-muted)] px-2 py-1 text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]"
                aria-expanded={expanded()}
                onClick={() => setExpanded((value) => !value)}
              >
                {expanded() ? 'Hide answers' : `Answered · ${answered().length} ›`}
              </button>
              <Show when={!expanded() && latest()}>
                {(card) => <span class={`min-w-0 flex-1 truncate text-[var(--text-muted)] ${TEXT}`}>{`${answeredLabel(card())}: ${answerSummary(card()) || card().title}`}</span>}
              </Show>
            </div>
            <Show when={expanded()}>
              <For each={answered()}>{(card) => <AnsweredQuestion card={card} />}</For>
            </Show>
          </Show>
        </div>
      </div>
    </Show>
  )
}
