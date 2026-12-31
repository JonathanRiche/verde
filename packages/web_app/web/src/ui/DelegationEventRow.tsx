import { Show, createMemo } from 'solid-js'

import { companion } from '../lib/companion_state'
import { delegationLabel, delegationStateWith, type SystemEvent } from '../lib/delegation_event'
import { questions } from '../lib/question_state'
import type { LivePane } from '../lib/types'
import { AnsweredQuestion } from './QuestionCard'

/// "Delegated to Moss · Map size": the user left a decision to a companion.
/// A quiet line of Verde's own, never the user's bubble and never the
/// instructions the companion got. Once it decided, its answer stands here.
export function DelegationEventRow(props: { event: SystemEvent; pane: LivePane }) {
  const card = createMemo(() => {
    const thread = props.pane.thread_id ?? ''
    return [...questions.cards(), ...(questions.history()[thread] ?? [])].find((row) => row.id === props.event.decision_id)
  })
  const settled = () => (card()?.status === 'resolved' && card()?.decided_by === 'companion' ? card() : undefined)
  const name = () => companion.companions().find((row) => row.id === props.event.companion_id)?.name || props.event.companion_name ||
    companion.companions().find((row) => row.thread_id === props.pane.thread_id)?.name || ''
  return (
    <Show when={settled()} fallback={
      <p role="note" data-find-ignore class="min-w-0 cursor-text px-1 text-left text-[12px] break-words text-[var(--text-subtle)] select-text">
        {delegationLabel(delegationStateWith(props.event, card()), name())}
      </p>
    }>
      {(row) => <AnsweredQuestion card={row()} />}
    </Show>
  )
}
