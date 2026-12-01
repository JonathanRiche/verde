import { expect, test } from 'bun:test'
import { createRoot } from 'solid-js'

import {
  GIT_TOAST_MS, GIT_TOAST_PR_MS, createGitChanges, gitActionState, joinPrText, parseStatusResult, prAlternateLabel, prCandidate, prEligible,
  prErrorText, prOfferAfterPush, prOutcomeTitle, prPrimaryLabel, prSubjectLines, splitPrText, toastHoldMs,
} from './git_changes.ts'

// Pure parts mirror the desktop tests in git_changes_controller.zig
// ("pull request offers follow pushed GitHub feature branches", "pull
// request text splits into title and body and back", "toasts offer Create
// PR and hold longer while they do"). Every RPC below is mocked; nothing
// reaches a daemon or GitHub.

const feature = { root: '/w', name: 'w', branch: 'feature/x', default_branch: 'main', is_default_branch: false, upstream: 'origin/feature/x', ahead: 0, behind: 0, has_remote: true, github: true, ahead_of_default: 2 }
const main = { root: '/w', name: 'w', branch: 'main', default_branch: 'main', is_default_branch: true, upstream: 'origin/main', ahead: 0, behind: 0, has_remote: true, github: true, ahead_of_default: 0 }

test('pull request offers follow pushed GitHub feature branches', () => {
  expect(prEligible(feature)).toBe(true)
  expect(prCandidate([{ ...main, root: '/l', name: 'l', upstream: null }, feature]).root).toBe('/w')
  for (const change of [{ github: false }, { is_default_branch: true }, { ahead: 1 }, { upstream: null }, { ahead_of_default: 0 }, { ahead_of_default: null }, { branch: null }]) {
    expect(prEligible({ ...feature, ...change })).toBe(false)
  }
  expect(prCandidate([])).toBeNull()
  // After a push: GitHub and not the default branch (cached facts from
  // before the push; a branch created by the commit counts).
  expect(prOfferAfterPush(feature, 'feature/x', false)).toBe(true)
  expect(prOfferAfterPush(main, 'main', false)).toBe(false)
  expect(prOfferAfterPush(main, 'feature/new', true)).toBe(true)
  expect(prOfferAfterPush(null, 'feature/x', false)).toBe(false)
  expect(prOfferAfterPush(feature, null, false)).toBe(false)
  expect(prOfferAfterPush({ ...feature, github: false }, 'feature/x', true)).toBe(false)
  // Status carries the PR facts; older daemons leave them unknown.
  const status = parseStatusResult({ workspace_id: 'ws', local_thread_id: 't1', repos: [{ ...feature }, { root: '/old', branch: 'x' }] })
  expect(status.repos[0]).toMatchObject({ github: true, ahead_of_default: 2 })
  expect(status.repos[1]).toMatchObject({ github: false, ahead_of_default: null })
})

test('pull request text splits into title and body and back', () => {
  expect(splitPrText('  Add dark mode\n\n\nAdds a toggle.\n- tokens\n')).toEqual({ title: 'Add dark mode', body: 'Adds a toggle.\n- tokens' })
  expect(splitPrText('Fix typo')).toEqual({ title: 'Fix typo', body: '' })
  expect(splitPrText(' \n ').title).toBe('')
  expect(joinPrText('Add dark mode', 'Adds a toggle.\n')).toBe('Add dark mode\n\nAdds a toggle.')
  expect(joinPrText(' Fix typo ', '  ')).toBe('Fix typo')
  expect(prOutcomeTitle({ number: 12, draft: false }, false)).toBe('Opened pull request #12')
  expect(prOutcomeTitle({ number: 3, draft: true }, false)).toBe('Opened draft pull request #3')
  expect(prOutcomeTitle({ number: 7, draft: false }, true)).toBe('Pull request #7 is already open')
  expect(prErrorText('gh_unauthenticated', 'GitHub CLI is not signed in.')).toBe('GitHub CLI is not signed in.')
  expect(prErrorText('method_not_found', 'x').startsWith('Restart Verde')).toBe(true)
  expect(prErrorText('gh_failed', '')).toBe('Could not reach GitHub.')
})

test('toasts offer Create PR and hold longer while they do', () => {
  expect(toastHoldMs({ tone: 'success' })).toBe(GIT_TOAST_MS)
  expect(toastHoldMs({ tone: 'success', action: { label: 'Create PR', run: () => {}, pr: true } })).toBe(GIT_TOAST_PR_MS)
  expect(toastHoldMs({ tone: 'error', action: { label: 'Create PR', run: () => {}, pr: true } })).toBeNull()
})

test('dialog labels, subjects and the header menu row match the desktop', () => {
  const ready = { phase: 'ready', creating: null, pending: null }
  expect([prPrimaryLabel(ready), prAlternateLabel(ready)]).toEqual(['Create pull request', 'Create draft'])
  expect([prPrimaryLabel({ ...ready, creating: false }), prAlternateLabel({ ...ready, creating: false })]).toEqual(['Creating…', 'Create draft'])
  expect([prPrimaryLabel({ ...ready, creating: true }), prAlternateLabel({ ...ready, creating: true })]).toEqual(['Create pull request', 'Creating draft…'])
  expect([prPrimaryLabel({ ...ready, pending: false }), prAlternateLabel({ ...ready, pending: true })]).toEqual(['Writing…', 'Writing…'])
  expect([prPrimaryLabel({ ...ready, phase: 'result' }), prAlternateLabel({ ...ready, phase: 'result' })]).toEqual(['Open in browser', 'Copy link'])
  expect(prPrimaryLabel({ ...ready, phase: 'load_error' })).toBe('Retry')
  expect(prSubjectLines(['a', 'b'])).toEqual(['• a', '• b'])
  expect(prSubjectLines(['a', 'b', 'c', 'd', 'e'])).toEqual(['… 2 earlier · c', '• d', '• e'])
  const summary = { local_thread_id: 't1', files: 1, additions: 1, deletions: 0, attention: 0 }
  const menu = (pull_request) => gitActionState({ summary, status: null, defaultAction: 'commit', pull_request }).menu.map((item) => item.label)
  expect(menu('hidden')).toEqual(['Commit…', 'Commit & push'])
  expect(menu('create')).toEqual(['Commit…', 'Commit & push', 'Create pull request…'])
  expect(menu('open')).toEqual(['Commit…', 'Commit & push', 'Open pull request'])
})

// ---- Flow against a mocked RPC layer ------------------------------------------

const flush = () => new Promise((resolve) => setTimeout(resolve, 0))
const settle = async () => { for (let i = 0; i < 6; i += 1) await flush() }
const deferred = () => { let resolve; const promise = new Promise((r) => { resolve = r }); return { promise, resolve } }

const PREPARED = {
  root: '/w', name: 'w', branch: 'feature/x', base: 'main', repository: 'acme/w', commits: 2,
  subjects: ['Add a', 'Add b'], title: 'Feature x', body: '- Add a\n- Add b',
}
const PR = { number: 42, url: 'https://github.com/acme/w/pull/42', title: 'Add dark mode', draft: false }
const STATUS = { workspace_id: 'ws', local_thread_id: 't1', repos: [feature] }

function harness(handler) {
  const calls = []
  const opened = []
  const reloaded = []
  let api, dispose
  createRoot((d) => {
    dispose = d
    api = createGitChanges({
      localCall: async (method, params) => { calls.push({ method, params }); return handler(method, params) },
      paneCall: async (_pane, method, params) => { calls.push({ method, params }); return handler(method, params) },
      route: () => ({ workspace_id: 'ws', local_thread_id: 't1', repository_id: 'primary', relative_cwd: null }),
      defaultAction: () => 'commit',
      afterPush: (pane) => reloaded.push(pane),
      openUrl: (url) => opened.push(url),
    })
  })
  return { api, calls, opened, reloaded, dispose }
}

test('prepare shows the commits text, then the model text; typing is kept and Create sends title and body', async () => {
  const message = deferred()
  const { api, calls, reloaded, dispose } = harness((method) => {
    if (method === 'git.changes.pr_prepare') return { result: PREPARED }
    if (method === 'git.changes.pr_message') return message.promise
    if (method === 'git.changes.pr_create') return { result: { root: '/w', branch: 'feature/x', base: 'main', pull_request: PR, existing: false } }
    return { result: {} }
  })
  api.openPullRequest({}, '/w')
  expect(api.pr().phase).toBe('loading')
  await settle()
  expect(api.pr().phase).toBe('ready')
  expect(api.pr().generated).toBe('Feature x\n\n- Add a\n- Add b')
  expect(api.pr().source).toBe('From commits')
  expect(api.pr().message_status).toBe('writing')
  expect(calls.find((call) => call.method === 'git.changes.pr_prepare').params)
    .toEqual({ workspace_id: 'ws', local_thread_id: 't1', repository_id: 'primary', relative_cwd: null, root: '/w' })
  // The user edits while the model writes; the model's text only replaces the placeholder.
  api.setPrText('My title\n\nMy body')
  message.resolve({ result: { title: 'Add dark mode', body: 'Adds a toggle.', provider: 'claude', model: 'sonnet' } })
  await settle()
  expect(api.pr().generated).toBe('Add dark mode\n\nAdds a toggle.')
  expect(api.pr().source).toBe('claude · sonnet')
  expect(api.prText()).toBe('My title\n\nMy body')
  expect(calls.find((call) => call.method === 'git.changes.pr_message').params).toEqual({ workspace_id: 'ws', root: '/w', local_thread_id: 't1' })

  api.createPullRequest(true)
  expect(api.pr().creating).toBe(true)
  expect(api.toast().title).toBe('Creating pull request…')
  await settle()
  expect(calls.find((call) => call.method === 'git.changes.pr_create').params)
    .toEqual({ workspace_id: 'ws', root: '/w', local_thread_id: 't1', title: 'My title', body: 'My body', draft: true })
  expect(api.pr()).toMatchObject({ phase: 'result', existing: false, creating: null, shown: PR })
  expect(api.toast()).toBeNull()
  expect(reloaded.length).toBe(1)
  dispose()
})

test('regenerate replaces typed text; Create while writing waits for the text', async () => {
  let message = deferred()
  const { api, calls, dispose } = harness((method) => {
    if (method === 'git.changes.pr_prepare') return { result: PREPARED }
    if (method === 'git.changes.pr_message') return message.promise
    if (method === 'git.changes.pr_create') return { result: { pull_request: PR } }
    return { result: {} }
  })
  api.openPullRequest({}, '/w')
  await settle()
  message.resolve({ result: { title: 'First', body: '' } })
  await settle()
  api.setPrText('typed')
  message = deferred()
  void api.regeneratePrMessage()
  expect(api.pr().message_status).toBe('writing')
  message.resolve({ result: { title: 'Second', body: 'Body' } })
  await settle()
  expect(api.prText()).toBe('')
  expect(api.pr().generated).toBe('Second\n\nBody')

  // Empty box while the model writes: Create waits, then uses the new text.
  message = deferred()
  void api.regeneratePrMessage()
  api.createPullRequest(false)
  expect(api.pr().pending).toBe(false)
  expect(api.prLocked()).toBe(true)
  expect(calls.some((call) => call.method === 'git.changes.pr_create')).toBe(false)
  message.resolve({ result: { title: 'Third', body: '' } })
  await settle()
  expect(calls.find((call) => call.method === 'git.changes.pr_create').params).toMatchObject({ title: 'Third', body: '', draft: false })
  expect(api.pr().phase).toBe('result')
  dispose()
})

test('a failed model text keeps the commits text and says so', async () => {
  const { api, dispose } = harness((method) => {
    if (method === 'git.changes.pr_prepare') return { result: PREPARED }
    if (method === 'git.changes.pr_message') return { ok: false, error: { code: 'capability_unavailable', message: 'No provider is set up to write messages.' } }
    return { result: {} }
  })
  api.openPullRequest({}, '/w')
  await settle()
  expect(api.pr().source).toBe('From commits · couldn\'t write one')
  expect(api.pr().error).toBeNull()
  expect(api.pr().generated).toBe('Feature x\n\n- Add a\n- Add b')
  // An explicit ↻ that fails shows the reason.
  await api.regeneratePrMessage()
  expect(api.pr().error).toBe('No provider is set up to write messages.')
  dispose()
})

test('an already open PR is shown instead of the form, and the menu then opens it', async () => {
  const { api, calls, opened, dispose } = harness((method) => {
    if (method === 'git.changes.status') return { result: STATUS }
    if (method === 'git.changes.pr_prepare') return { result: { ...PREPARED, existing: { ...PR, number: 7 } } }
    return { result: {} }
  })
  await api.refreshStatus({})
  // Nothing to commit or push hides the header (as on desktop); its menu
  // carries the row whenever the header shows.
  expect(api.actionState({}).visible).toBe(false)
  expect(api.actionState({}).menu.at(-1)).toEqual({ action: 'pull_request', label: 'Create pull request…', disabled: false })
  expect(api.prMenu('t1')).toBe('create')
  api.runAction({}, 'pull_request')
  await settle()
  expect(api.pr()).toMatchObject({ phase: 'result', existing: true, shown: { number: 7, url: PR.url } })
  expect(calls.some((call) => call.method === 'git.changes.pr_message')).toBe(false)
  expect(api.prMenu('t1')).toBe('open')
  api.closePullRequest()
  expect(api.pr()).toBeNull()
  api.startPullRequest({})
  expect(opened).toEqual([PR.url])
  expect(api.pr()).toBeNull()
  dispose()
})

test('each daemon error code shows its one-line message verbatim', async () => {
  const messages = {
    gh_missing: 'GitHub CLI (gh) is not installed. Install it from cli.github.com to open pull requests.',
    gh_unauthenticated: 'GitHub CLI is not signed in. Run `gh auth login`, then try again.',
    not_github: 'The push remote is not on GitHub.',
    detached_head: 'HEAD is detached. Switch to a branch to open a pull request.',
    on_default_branch: 'This is the default branch.',
    no_default_branch: 'Couldn\'t tell this repository\'s default branch (no origin/HEAD, main or master).',
    nothing_ahead: 'Nothing to open a pull request for.',
    not_pushed: 'Push the branch first.',
    gh_failed: 'GraphQL: something went wrong',
  }
  for (const [code, message] of Object.entries(messages)) {
    const { api, dispose } = harness((method) => (method === 'git.changes.pr_prepare' ? { ok: false, error: { code, message } } : { result: {} }))
    api.openPullRequest({}, null)
    await settle()
    expect(api.pr()).toMatchObject({ phase: 'load_error', error: message })
    dispose()
  }
  // Create can fail too (re-checked by the daemon): the form stays with the reason.
  const { api, calls, dispose } = harness((method) => {
    if (method === 'git.changes.pr_prepare') return { result: PREPARED }
    if (method === 'git.changes.pr_message') return { result: { title: 'T', body: '' } }
    if (method === 'git.changes.pr_create') return { ok: false, error: { code: 'not_pushed', message: messages.not_pushed } }
    return { result: {} }
  })
  api.openPullRequest({}, null)
  await settle()
  // No root: the daemon picks the repository.
  expect('root' in calls.find((call) => call.method === 'git.changes.pr_prepare').params).toBe(false)
  api.createPullRequest(false)
  await settle()
  expect(api.pr()).toMatchObject({ phase: 'ready', creating: null, error: messages.not_pushed })
  dispose()
})

test('an older daemon asks for a restart; a blank title is refused locally', async () => {
  const { api, calls, dispose } = harness((method) => {
    if (method === 'git.changes.pr_prepare') return { result: { ...PREPARED, title: '', body: '' } }
    if (method === 'git.changes.pr_message') return { ok: false, error: { code: 'method_not_found', message: 'unknown method' } }
    return { result: {} }
  })
  api.openPullRequest({}, '/w')
  await settle()
  api.createPullRequest(false)
  expect(api.pr().error).toBe('Write a title on the first line.')
  expect(calls.some((call) => call.method === 'git.changes.pr_create')).toBe(false)
  dispose()
  const older = harness(() => ({ ok: false, error: { code: 'method_not_found', message: 'unknown method' } }))
  older.api.openPullRequest({}, null)
  await settle()
  expect(older.api.pr().error).toBe('Restart Verde to open pull requests (the running daemon is older than this app).')
  older.dispose()
})

test('a push to a GitHub feature branch offers Create PR; the default branch does not', async () => {
  let status = STATUS
  const { api, dispose } = harness((method) => {
    if (method === 'git.changes.status') return { result: status }
    if (method === 'git.changes.push') return { result: { push: 'pushed' } }
    if (method === 'git.changes.pr_prepare') return { result: PREPARED }
    if (method === 'git.changes.pr_message') return { result: { title: 'T', body: '' } }
    return { result: {} }
  })
  status = { ...STATUS, repos: [{ ...feature, ahead: 2 }] }
  await api.refreshStatus({})
  await api.push({})
  expect(api.toast()).toMatchObject({ tone: 'success', action: { label: 'Create PR', pr: true } })
  expect(toastHoldMs(api.toast())).toBe(GIT_TOAST_PR_MS)
  api.toast().action.run()
  await settle()
  expect(api.pr()).toMatchObject({ phase: 'ready', root: '/w' })
  api.closePullRequest()

  status = { ...STATUS, repos: [{ ...main, ahead: 1 }] }
  await api.refreshStatus({})
  await api.push({})
  expect(api.toast().tone).toBe('success')
  expect(api.toast().action).toBeUndefined()
  dispose()
})

test('the dialog stays up while a create is running', async () => {
  const create = deferred()
  const { api, dispose } = harness((method) => {
    if (method === 'git.changes.pr_prepare') return { result: PREPARED }
    if (method === 'git.changes.pr_message') return { result: { title: 'T', body: '' } }
    if (method === 'git.changes.pr_create') return create.promise
    return { result: {} }
  })
  api.openPullRequest({}, '/w')
  await settle()
  api.createPullRequest(false)
  api.closePullRequest()
  expect(api.pr()).not.toBeNull()
  create.resolve({ result: { pull_request: { ...PR, draft: false }, existing: true } })
  await settle()
  expect(api.pr()).toMatchObject({ phase: 'result', existing: true })
  dispose()
})

test('Commit & push onto a GitHub feature branch offers Create PR (also for a branch the commit created)', async () => {
  const review = {
    review_id: 'r1', workspace_id: 'ws', local_thread_id: 't1', turn_running: false, default_action: 'commit',
    repos: [{ root: '/w', name: 'w', branch: 'main', default_branch: 'main', is_default_branch: true, has_remote: true, files: [
      { path: 'a.ts', status: 'modified', ownership: 'mine', other_threads: [], additions: 1, deletions: 0, binary: false, hunk_selectable: false, preview_truncated: false, hunks: [] },
    ] }],
  }
  const { api, dispose } = harness((method) => {
    if (method === 'git.changes.status') return { result: { ...STATUS, repos: [{ ...main }] } }
    if (method === 'git.changes.review') return { result: review }
    if (method === 'git.changes.commit_message') return { result: { message: 'Add a', branch: 'feature/add-a' } }
    if (method === 'git.changes.commit') {
      return { result: { workspace_id: 'ws', local_thread_id: 't1', files: 1, repos: [{ root: '/w', commit: 'abcdef1', short_commit: 'abcdef1', subject: 'Add a', files: 1, branch: 'feature/add-a', branch_created: true, push: 'pushed', push_message: null, index_reset: false }] } }
    }
    return { result: {} }
  })
  await api.refreshStatus({})
  api.openSheet({}, { mode: 'commit_and_push' })
  await settle()
  await api.commit('commit_and_push', true)
  expect(api.toast()).toMatchObject({ tone: 'success', title: 'Committed & pushed 1 file', action: { label: 'Create PR', pr: true } })
  dispose()
})
