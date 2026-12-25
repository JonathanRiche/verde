import { describe, expect, test } from 'bun:test'
import { APPROVAL_CUT, APPROVAL_GONE, approvalCardText, createApprovalTracker, readApprovalRequest, sameApproval } from './approvals'
import { answerApproval, parseNeedsCards } from './companion_r2'
import { approvalFromTurn, pendingApprovalForPane, mergeLocalTurnSnapshot, isLocalTurnRequest, requestApprovalResolution } from './store'

const details = { call_id: 'call-1', title: 'Run command?', body: 'Permission to run the command' }
const turn = { turn_id: 'turn-1', workspace_id: 'w', local_thread_id: 'thread-1', status: 'waiting_approval', pending_approval: details }
const pane = { kind: 'chat', workspace_id: 'w', pane_id: 1, thread_id: 'thread-1' }
const approval = { turn_id: 'turn-1', ...details }

// Use the same reconciliation and pane selection path as snapshot/tail delivery.
function approvalHarness() {
  const tracker = createApprovalTracker()
  let turns = []
  const tails = {}
  return {
    tracker,
    deliver(value, source) {
      const observed = tracker.reconcile(value, source)
      turns = [{ ...turn, ...observed }]
      tails[observed.turn_id] = approvalFromTurn(observed)
    },
    pending() {
      const pending = pendingApprovalForPane(pane, turns, tails)
      return pending && !tracker.isSubmitted(pending) ? pending : null
    },
    status: () => turns[0]?.status,
  }
}

describe('approval response races', () => {
  test('success suppresses repeats until authoritative state advances', async () => {
    const state = approvalHarness()
    state.deliver({ ...turn, next_seq: 2 }, 'snapshot')
    let calls = 0
    const send = async () => { calls++ }
    expect(await state.tracker.resolve(approval, send)).toBe(true)
    expect(state.pending()).toBeNull()
    expect(await state.tracker.resolve(approval, send)).toBe(false)
    state.deliver({ ...turn, next_seq: 2 }, 'tail')
    expect(state.pending()).toBeNull()
    expect(calls).toBe(1)
    state.deliver({ ...turn, next_seq: 3, pending_approval: { ...details, call_id: 'call-2' } }, 'tail')
    expect(state.pending()?.call_id).toBe('call-2')
    expect(state.tracker.isSubmitted(approval)).toBe(false)
    expect(await state.tracker.resolve(state.pending(), send)).toBe(true)
    expect(calls).toBe(2)
  })
  test('concurrent resolves are blocked and failed requests can be retried', async () => {
    const tracker = createApprovalTracker()
    tracker.reconcile(turn, 'snapshot')
    let reject
    const first = tracker.resolve(approval, () => new Promise((_, fail) => { reject = fail }))
    expect(await tracker.resolve(approval, async () => { throw new Error('duplicate') })).toBe(false)
    reject(new Error('offline'))
    await expect(first).rejects.toThrow('offline')
    expect(tracker.isSubmitted(approval)).toBe(false)
    expect(await tracker.resolve(approval, async () => {})).toBe(true)
  })
  test('advancing during a resolve does not suppress the next approval', async () => {
    const state = approvalHarness()
    state.deliver({ ...turn, next_seq: 2 }, 'snapshot')
    let finish
    const result = state.tracker.resolve(approval, () => new Promise((resolve) => { finish = resolve }))
    state.deliver({ ...turn, next_seq: 3, pending_approval: { ...details, call_id: 'call-2' } }, 'tail')
    finish()
    await result
    expect(state.pending()?.call_id).toBe('call-2')
    expect(state.tracker.isSubmitted(approval)).toBe(false)
  })
  test('delayed snapshots cannot replace or hide newer tail approvals', () => {
    const state = approvalHarness()
    state.deliver({ ...turn, next_seq: 3, pending_approval: { ...details, call_id: 'call-2' } }, 'tail')
    for (const pending_approval of [details, null]) {
      state.deliver({ ...turn, next_seq: 2, pending_approval }, 'snapshot')
      expect(state.pending()?.call_id).toBe('call-2')
    }
    // A genuinely newer snapshot must still be accepted.
    state.deliver({ ...turn, next_seq: 4, pending_approval: { ...details, call_id: 'call-3' } }, 'snapshot')
    expect(state.pending()?.call_id).toBe('call-3')
    state.deliver({ ...turn, next_seq: 3 }, 'tail')
    expect(state.pending()?.call_id).toBe('call-3')
  })
  test('resolution at the same sequence cannot be undone by either transport', () => {
    for (const source of ['snapshot', 'tail']) {
      const state = approvalHarness()
      state.deliver({ ...turn, next_seq: 2 }, 'snapshot')
      state.deliver({ ...turn, next_seq: 2, status: 'running', pending_approval: null }, 'tail')
      state.deliver({ ...turn, next_seq: 2 }, source)
      expect(state.pending()).toBeNull()
      expect(state.status()).toBe('running')
    }
  })
  test('completed, failed and cancelled turns cannot be resurrected', () => {
    for (const status of ['completed', 'failed', 'aborted']) {
      const state = approvalHarness()
      state.deliver({ ...turn, next_seq: 3, status }, 'tail')
      state.deliver({ ...turn, next_seq: 2 }, 'snapshot')
      expect(state.pending()).toBeNull()
      expect(state.status()).toBe(status)
    }
  })
})

describe('approval recovery and tail state', () => {
  test('restores full details from a snapshot before tailing', () => {
    expect(pendingApprovalForPane(pane, [turn], {})).toEqual(approval)
    expect(approvalFromTurn(turn)).toEqual(approval)
  })
  test('tail details supersede snapshots and null clears on resume', () => {
    const next = { ...approval, call_id: 'call-2' }
    expect(pendingApprovalForPane(pane, [turn], { 'turn-1': next })).toEqual(next)
    expect(pendingApprovalForPane(pane, [turn], { 'turn-1': null })).toBeNull()
    expect(approvalFromTurn({ ...turn, status: 'running', pending_approval: null })).toBeNull()
  })
  test('terminal turns clear even if approval details linger', () => {
    for (const status of ['completed', 'failed', 'aborted']) {
      expect(approvalFromTurn({ ...turn, status })).toBeNull()
      expect(pendingApprovalForPane(pane, [{ ...turn, status }], { 'turn-1': approval })).toBeNull()
    }
  })
  test('isolates threads, workspaces, and reused pane ids', () => {
    for (const patch of [{ thread_id: 'other' }, { workspace_id: 'other' }, { kind: 'terminal' }]) {
      expect(pendingApprovalForPane({ ...pane, ...patch }, [turn], { 'turn-1': approval })).toBeNull()
    }
    expect(pendingApprovalForPane(pane, [turn, { ...turn, turn_id: 'turn-2', pending_approval: null }], { 'turn-1': approval })).toBeNull()
  })
  test('local recovery preserves remote approvals without resurrecting local turns', () => {
    const remote = { ...turn, profile_id: 'remote' }
    const recovered = mergeLocalTurnSnapshot([remote], [{ ...turn, turn_id: 'old-local' }])
    expect(recovered).toEqual([remote])
    expect(pendingApprovalForPane(pane, recovered, {})).toEqual(approval)
    expect(mergeLocalTurnSnapshot([turn], [])).toEqual([])
  })
  test('a call-id-only bookkeeping event cannot fabricate approval details', () => {
    for (const pending_approval of [null, true, { call_id: 'call-1' }, { ...details, call_id: '' }]) {
      expect(approvalFromTurn({ ...turn, pending_approval })).toBeNull()
    }
  })
})

describe('what a request shows', () => {
  const request = {
    kind: 'command', text: 'make all', exact: true, whole: true, more: 0, speaker: 'Claude', says: 'Build',
    notes: ['Runs in the background.'], warnings: [], card: { text: 'make all\nClaude says: Build', cut: false },
  }
  test('the parts come from the turn; an older or unknown form leaves title and body', () => {
    expect(approvalFromTurn({ ...turn, pending_approval: { ...details, request } }).request).toEqual({
      kind: 'command', text: 'make all', exact: true, whole: true, speaker: 'Claude', says: 'Build',
      notes: ['Runs in the background.'], warnings: [], card: { text: 'make all\nClaude says: Build', cut: false },
    })
    for (const bad of [undefined, null, 'make all', {}, { ...request, text: 5 }]) {
      expect(approvalFromTurn({ ...turn, pending_approval: { ...details, request: bad } })).toEqual(approval)
    }
    // What isn't known to be complete counts as cut.
    const bare = readApprovalRequest({ kind: 'tool', text: 'x', speaker: 'Grok' })
    expect([bare.exact, bare.whole, bare.card.cut]).toEqual([false, false, true])
  })
  test('a cut card says so, also from a daemon that does not', () => {
    expect(approvalCardText('make all', false)).toEqual({ text: 'make all', cut: false })
    expect(approvalCardText('make all', undefined)).toEqual({ text: 'make all', cut: false })
    expect(approvalCardText(`make …\n${APPROVAL_CUT}`, true)).toEqual({ text: `make …\n${APPROVAL_CUT}`, cut: true })
    const old = approvalCardText('y'.repeat(280), undefined)
    expect(old.cut).toBe(true)
    expect(old.text.endsWith(APPROVAL_CUT)).toBe(true)
    // Bytes count, not characters.
    expect(approvalCardText('é'.repeat(140), undefined).cut).toBe(true)
    const [cut, whole, proposal] = parseNeedsCards({ cards: [
      { kind: 'approval', id: 'a', summary: 'make …', cut: true, turn_id: 't', call_id: 'c' },
      { kind: 'approval', id: 'b', summary: 'make all', cut: false, turn_id: 't', call_id: 'd' },
      { kind: 'routine_proposal', id: 'r', prompt: 'z'.repeat(400) },
    ] })
    expect([cut.cut, whole.cut, proposal.cut]).toEqual([true, false, undefined])
    expect(proposal.body).toBe('z'.repeat(400))
  })
  test('only the same turn and call are the same request', () => {
    expect(sameApproval(approval, approval)).toBe(true)
    expect(sameApproval({ ...approval, call_id: 'call-2' }, approval)).toBe(false)
    expect(sameApproval({ ...approval, turn_id: 'turn-2' }, approval)).toBe(false)
    expect(sameApproval(null, approval)).toBe(false)
  })
})

describe('approval RPC', () => {
  test('both cards name the request and say it when that one no longer waits', async () => {
    const sent = []
    const reply = (error) => async (method, params) => { sent.push([method, params]); return error ? { ok: false, error } : { ok: true, result: { accepted: true } } }
    const answers = [
      (call) => requestApprovalResolution(approval, 'approve', call),
      (call) => answerApproval(call, 'turn-1', 'call-1', 'approve'),
    ]
    for (const answer of answers) {
      await answer(reply())
      await expect(answer(reply({ code: 'not_found', message: 'approval not found' }))).rejects.toThrow(APPROVAL_GONE)
      await expect(answer(reply({ code: 'access_denied', message: 'not yours' }))).rejects.toThrow('not yours')
    }
    expect(sent).toHaveLength(6)
    for (const call of sent) expect(call).toEqual(['chat.turn.approve', { turn_id: 'turn-1', call_id: 'call-1', decision: 'approve' }])
  })
  test('paired local turns do not require the owner-only catalog; remote turns never fall back', () => {
    expect(isLocalTurnRequest(pane, [turn], { turn_id: 'turn-1' })).toBe(true)
    expect(isLocalTurnRequest(pane, [{ ...turn, profile_id: 'remote' }], { turn_id: 'turn-1' })).toBe(false)
    expect(isLocalTurnRequest({ ...pane, thread_id: 'other' }, [turn], { turn_id: 'turn-1' })).toBe(false)
    expect(isLocalTurnRequest(pane, [turn], {})).toBe(false)
  })
})
