import { expect, test } from 'bun:test'
import { readFileSync } from 'node:fs'
import { createRoot } from 'solid-js'

import {
  ASSIGNED_FALLBACK_NOTE, MAX_ISSUES_PER_MESSAGE, attachOutcomeNotice, composeIssuePrompt, createIssueApi, createIssueChips,
  createIssuePicker, createLatestSearch, filterIssues, hasIssueBlock, issueCardLabel, issueChipImagesNote, issueChipLabel,
  issueCommandReference, issueKind, issueRowMeta, issueSegments, issueSendPlan, issueShortLabel, issueTitleHint, issueUserText,
  nextIssueBlock, parseIssueUrl, parseU32, pastedIssueReference, shouldFallbackToOpen, updatedLabel,
} from './issues.ts'
import { LOCAL_COMMANDS, parseSlashCommand } from './composer_commands.ts'
import { DAEMON_UPDATE_NEEDED } from './daemon_update.ts'

// Shared with client_core shared/issue_context.zig; never edit one side only.
const fixtures = JSON.parse(readFileSync(new URL('../../../../client_core/src/shared/fixtures/issue_context.json', import.meta.url), 'utf8'))

test('fixture file is the shared client_core one and is not empty', () => {
  expect(fixtures.blocks.length).toBeGreaterThan(0)
  expect(fixtures.urls.length).toBeGreaterThan(0)
  expect(fixtures.compose.length).toBeGreaterThan(0)
})

test('context blocks parse into cards and user text (shared fixtures)', () => {
  for (const fixture of fixtures.blocks) {
    const label = `fixture ${fixture.name}`
    expect([label, issueUserText(fixture.body)]).toEqual([label, fixture.user_text])
    const cards = []
    for (let block = nextIssueBlock(fixture.body, 0); block; block = nextIssueBlock(fixture.body, block.end)) {
      cards.push({ kind: block.kind, repository: block.repository, number: block.number, url: block.url, title: block.title, state: block.state, label: issueCardLabel(block) })
    }
    expect([label, cards]).toEqual([label, fixture.cards])
    expect([label, hasIssueBlock(fixture.body)]).toEqual([label, fixture.cards.length > 0])
    // Segments carry the same blocks in order.
    expect(issueSegments(fixture.body).filter((segment) => segment.kind === 'block').map((segment) => segment.block.number)).toEqual(fixture.cards.map((card) => card.number))
  }
})

test('pasted GitHub issue and pull request urls are recognised (shared fixtures)', () => {
  for (const fixture of fixtures.urls) {
    const found = parseIssueUrl(fixture.input)
    expect([fixture.input, found !== null]).toEqual([fixture.input, fixture.ok])
    if (!found) continue
    expect([fixture.input, found]).toEqual([fixture.input, { host: fixture.host, owner: fixture.owner, repo: fixture.repo, number: fixture.number, kind: fixture.kind }])
  }
})

test('composed prompts add the default line only for a blank draft (shared fixtures)', () => {
  for (const fixture of fixtures.compose) {
    expect(composeIssuePrompt(fixture.draft, issueKind(fixture.kind), fixture.contexts)).toBe(fixture.expected)
  }
})

test('segments alternate user text and blocks', () => {
  const body = 'Fix it\n\n<github_issue v="1" repo="a/b" number="1" kind="issue" url="u">\nGitHub issue a/b#1 (open).\nTitle: T\n</github_issue>\n\nthanks'
  const segments = issueSegments(body)
  expect(segments.map((segment) => segment.kind)).toEqual(['text', 'block', 'text'])
  expect(segments[0].text).toBe('Fix it')
  expect(segments[1].block.number).toBe(1)
  expect(segments[1].block.content).toBe('GitHub issue a/b#1 (open).\nTitle: T')
  expect(segments[2].text).toBe('thanks')
})

test('blocks with CRLF, an empty body, or a bad number', () => {
  const crlf = '<github_issue v="1" repo="a/b" number="9" url="u">\r\nGitHub issue a/b#9 (closed, completed).\r\nTitle: Crlf \r\n</github_issue>\r\nafter'
  const block = nextIssueBlock(crlf)
  expect(block && { state: block.state, title: block.title, end: crlf.slice(block.end) }).toEqual({ state: 'closed', title: 'Crlf', end: '\nafter' })
  // Zig parseInt(u32) rules: sign, separators, overflow.
  expect([parseU32('+7'), parseU32('1_000'), parseU32('-0'), parseU32('-1'), parseU32('_1'), parseU32('4294967296'), parseU32('')]).toEqual([7, 1000, 0, null, null, null, null])
  expect(nextIssueBlock('<github_issue v="1" repo="a/b" number="x">\nT\n</github_issue>')).toBeNull()
  const empty = nextIssueBlock('<github_issue v="1" repo="a/b" number="2">\n</github_issue>')
  expect(empty && { content: empty.content, label: issueCardLabel(empty) }).toEqual({ content: '', label: 'Issue #2' })
})

test('urls: case, trailing paths, overflow, and hosts', () => {
  expect(parseIssueUrl('HTTPS://GitHub.com/o/r/pull/3/files')).toEqual({ host: 'GitHub.com', owner: 'o', repo: 'r', number: 3, kind: 'pull_request' })
  expect(parseIssueUrl('<https://github.com/o/r/issues/4>')?.number).toBe(4)
  expect(parseIssueUrl('https://github.com/o/r/Issues/4')).toBeNull()
  expect(parseIssueUrl('https://github.com/o/r/issues/4294967296')).toBeNull()
  expect(parseIssueUrl('https://ghe.com/o/r/issues/1')).toBeNull()
  expect(parseIssueUrl('https://evil_host.ghe.com/o/r/issues/1')).toBeNull()
  expect(parseIssueUrl('https://github.com/o/r%2F/issues/1')).toBeNull()
  expect(parseIssueUrl(`https://github.com/o/r/issues/1?${'x'.repeat(520)}`)).toBeNull()
})

test('a paste attaches only when it is exactly one issue or pull request url', () => {
  expect(pastedIssueReference('  https://github.com/cli/cli/issues/15196#issuecomment-123 \n')).toBe('https://github.com/cli/cli/issues/15196')
  expect(pastedIssueReference('https://octo.ghe.com/team/svc/pull/7/files?w=1')).toBe('https://octo.ghe.com/team/svc/pull/7')
  expect(pastedIssueReference('see https://github.com/cli/cli/issues/1')).toBeNull()
  expect(pastedIssueReference('https://github.com/cli/cli/issues/1\nhttps://github.com/cli/cli/issues/2')).toBeNull()
  expect(pastedIssueReference('#12')).toBeNull()
})

test('/issue is a local command and takes exactly one reference', () => {
  expect(LOCAL_COMMANDS.some((row) => row.name === '/issue')).toBe(true)
  const parsed = parseSlashCommand('/issue  cli/cli#12 ')
  expect(parsed).toMatchObject({ kind: 'local', name: '/issue', args: 'cli/cli#12' })
  expect(issueCommandReference(parsed.args)).toBe('cli/cli#12')
  expect(issueCommandReference('  ')).toBeNull()
  expect(issueCommandReference('12 13')).toBeNull()
  expect(issueCommandReference('https://github.com/o/r/issues/1')).toBe('https://github.com/o/r/issues/1')
})

const ref = (key, extra = {}) => ({ tracker: 'github', host: 'github.com', repository: 'acme/app', key, number: Number(key), kind: 'issue', url: `https://github.com/acme/app/issues/${key}`, title: `Issue ${key}`, ...extra })
const view = (key, extra = {}) => ({ summary: { ref: ref(key, extra.ref), state: 'open', labels: [], assignees: [], chats: [] }, context_text: `<github_issue v="1">\n${key}\n</github_issue>\n`, image_links: extra.image_links ?? 0 })

function deferred() {
  let resolve
  const promise = new Promise((done) => { resolve = done })
  return { promise, resolve }
}
const flush = () => new Promise((resolve) => setTimeout(resolve, 0))

test('chips: paste url attaches, loads, labels, and counts images', async () => {
  const views = new Map()
  const chips = createRoot(() => createIssueChips({ view: (_key, reference) => { const d = deferred(); views.set(reference, d); return d.promise } }))
  const url = 'https://github.com/acme/app/issues/7'
  expect(chips.attach('p', url, 'paste')).toBe('attached')
  expect(chips.list('p')[0]).toMatchObject({ status: 'loading', reference: url })
  expect(issueChipLabel(chips.list('p')[0])).toBe(url)
  views.get(url).resolve({ ok: true, value: view('7', { image_links: 2 }) })
  await flush()
  const [chip] = chips.list('p')
  expect(chip.status).toBe('ready')
  expect(issueChipLabel(chip)).toBe('#7 Issue 7')
  expect(issueChipImagesNote(chip)).toBe('2 images not attached')
  // The same issue again (by url) is a duplicate.
  expect(chips.attach('p', url, 'paste')).toBe('duplicate')
  expect(attachOutcomeNotice('duplicate')).toBe('That issue is already attached.')
})

test('chips: foreign or unparseable pasted urls vanish; other failures stay with retry', async () => {
  const answers = []
  const chips = createRoot(() => createIssueChips({ view: () => Promise.resolve(answers.shift()) }))
  answers.push({ ok: false, error: { code: 'not_workspace_repository', message: 'o/x isn’t a remote of this workspace.' } })
  chips.attach('p', 'https://github.com/o/x/issues/1', 'paste')
  answers.push({ ok: false, error: { code: 'invalid_reference', message: 'bad' } })
  chips.attach('p', 'https://github.com/o/x/issues/2', 'paste')
  await flush()
  expect(chips.list('p')).toEqual([])
  // Typed /issue keeps the error so the user sees why.
  answers.push({ ok: false, error: { code: 'invalid_reference', message: 'Use an issue number.' } })
  chips.attach('p', 'nope', 'command')
  answers.push({ ok: false, error: { code: 'gh_unauthenticated', message: 'Sign in.' } })
  chips.attach('p', 'https://github.com/acme/app/issues/3', 'paste')
  await flush()
  expect(chips.list('p').map((chip) => [chip.status, chip.error?.code])).toEqual([['error', 'invalid_reference'], ['error', 'gh_unauthenticated']])
  answers.push({ ok: true, value: view('3') })
  chips.retry('p', chips.list('p')[1].id)
  expect(chips.list('p')[1].status).toBe('loading')
  await flush()
  expect(chips.list('p')[1].status).toBe('ready')
  chips.remove('p', chips.list('p')[0].id)
  expect(chips.list('p').map((chip) => chip.reference)).toEqual(['https://github.com/acme/app/issues/3'])
})

test('chips: at most three per message, two references to one issue keep one chip', async () => {
  const chips = createRoot(() => createIssueChips({ view: (_key, reference) => Promise.resolve({ ok: true, value: view(reference.replace(/\D/g, '') || '1') }) }))
  expect(chips.attach('p', '#1', 'command')).toBe('attached')
  expect(chips.attach('p', 'acme/app#1', 'command')).toBe('attached')
  await flush()
  expect(chips.list('p').length).toBe(1)
  chips.attach('p', '#2', 'command')
  chips.attach('p', '#3', 'command')
  expect(chips.attach('p', '#4', 'command')).toBe('limit')
  expect(chips.count('p')).toBe(MAX_ISSUES_PER_MESSAGE)
  expect(attachOutcomeNotice('limit')).toBe('A message can carry at most 3 issues.')
  // Chips are per composer.
  expect(chips.list('other')).toEqual([])
  await flush()
  const taken = chips.take('p')
  expect(taken.length).toBe(3)
  expect(chips.list('p')).toEqual([])
  chips.restore('p', taken)
  expect(chips.list('p').map((chip) => chip.id)).toEqual(taken.map((chip) => chip.id))
})

test('a removed chip ignores its late reply', async () => {
  const d = deferred()
  const chips = createRoot(() => createIssueChips({ view: () => d.promise }))
  chips.attach('p', '#5', 'command')
  chips.remove('p', chips.list('p')[0].id)
  d.resolve({ ok: true, value: view('5') })
  await flush()
  expect(chips.list('p')).toEqual([])
})

test('send plan: compose with the default line, wait for loading, refuse failed chips', () => {
  const ready = (key, kind = 'issue') => ({ id: key, reference: `#${key}`, source: 'command', status: 'ready', view: view(key, { ref: { kind } }) })
  expect(issueSendPlan('', [ready('7')])).toEqual({ text: 'Resolve this GitHub issue.\n\n<github_issue v="1">\n7\n</github_issue>', refs: [ref('7')] })
  expect(issueSendPlan('  only the API  ', [ready('7'), ready('8')]).text).toBe('only the API\n\n<github_issue v="1">\n7\n</github_issue>\n\n<github_issue v="1">\n8\n</github_issue>')
  expect(issueSendPlan('', [ready('9', 'pull_request')]).text.startsWith('Address the review feedback on this pull request.\n\n')).toBe(true)
  expect(issueSendPlan('hi', [])).toEqual({ text: 'hi', refs: [] })
  expect(issueSendPlan('', [])).toEqual({ text: '', refs: [] })
  expect(issueSendPlan('x', [{ id: 'a', reference: '#1', source: 'paste', status: 'loading' }])).toHaveProperty('error')
  expect(issueSendPlan('x', [{ id: 'a', reference: '#1', source: 'paste', status: 'error', error: { code: 'gh_failed', message: 'm' } }])).toHaveProperty('error')
  expect(issueTitleHint([ready('7')])).toBe('#7 Issue 7')
})

test('rpc wrappers send the contract shapes and keep daemon error lines', async () => {
  const calls = []
  const replies = [
    { ok: true, result: { repo: { root: '/r', name: 'r', host: 'github.com', repository: 'acme/app', remote: 'origin' }, issues: [{ ref: ref('1'), state: 'open' }] } },
    { ok: false, error: { code: 'issue_not_found', message: 'acme/app has no issue or pull request #9.' } },
    { ok: true, result: { links: [ref('1')], store_revision: 4 } },
  ]
  const api = createIssueApi(async (method, params) => { calls.push([method, params]); return replies.shift() })
  const listed = await api.list({ workspace_id: 'ws', filter: 'assigned', query: '', limit: 50, root: null })
  expect(listed.ok && listed.value.issues[0].labels).toEqual([])
  const viewed = await api.view({ workspace_id: 'ws', reference: '#9' })
  expect(viewed).toEqual({ ok: false, error: { code: 'issue_not_found', message: 'acme/app has no issue or pull request #9.' } })
  const linked = await api.link({ workspace_id: 'ws', local_thread_id: 't', ref: ref('1') })
  expect(linked.ok && linked.value.links.length).toBe(1)
  expect(calls).toEqual([
    ['issue.list', { workspace_id: 'ws', filter: 'assigned', query: '', limit: 50 }],
    ['issue.view', { workspace_id: 'ws', reference: '#9' }],
    ['chat.issue.link', { workspace_id: 'ws', local_thread_id: 't', ref: ref('1'), linked: true }],
  ])
  const old = createIssueApi(async () => ({ ok: false, error: { code: 'method_not_found', message: 'issue.list' } }))
  expect((await old.list({ workspace_id: 'ws' })).error.message).toBe(DAEMON_UPDATE_NEEDED)
  const thrown = createIssueApi(async () => { throw new Error('socket closed') })
  expect(await thrown.view({ workspace_id: 'ws', reference: '#1' })).toEqual({ ok: false, error: { code: 'transport', message: 'socket closed' } })
})

function fakeTimers() {
  let now = 0
  let next = 1
  const pending = new Map()
  return {
    timers: { set: (callback, ms) => { const id = next++; pending.set(id, { at: now + ms, callback }); return id }, clear: (id) => pending.delete(id) },
    advance(ms) {
      now += ms
      for (const [id, entry] of [...pending].sort((a, b) => a[1].at - b[1].at)) {
        if (entry.at <= now) { pending.delete(id); entry.callback() }
      }
    },
    size: () => pending.size,
  }
}

test('search waits 300 ms, needs 2 characters, and the latest query wins', async () => {
  const clock = fakeTimers()
  const runs = []
  const delivered = []
  const search = createLatestSearch({
    run: (query) => { const d = deferred(); runs.push({ query, d }); return d.promise },
    deliver: (query, value) => delivered.push([query, value]),
    timers: clock.timers,
  })
  expect(search.update('a')).toBe(false)
  expect(clock.size()).toBe(0)
  search.update('ab')
  clock.advance(299)
  expect(runs.length).toBe(0)
  search.update('abc') // restarts the debounce
  clock.advance(299)
  expect(runs.length).toBe(0)
  clock.advance(1)
  expect(runs.map((run) => run.query)).toEqual(['abc'])
  search.update('abcd')
  clock.advance(300)
  expect(runs.map((run) => run.query)).toEqual(['abc', 'abcd'])
  // The newer reply lands first, then the stale one must be ignored.
  runs[1].d.resolve('second')
  runs[0].d.resolve('first')
  await flush()
  expect(delivered).toEqual([['abcd', 'second']])
  // Clearing the query cancels an in-flight search too.
  search.now('xyz')
  search.update('')
  runs[2].d.resolve('late')
  await flush()
  expect(delivered.length).toBe(1)
})

const summary = (key, extra = {}) => ({ ref: ref(key, { title: extra.title ?? `Issue ${key}` }), state: 'open', labels: extra.labels ?? [], assignees: extra.assignees ?? [], author: extra.author ?? 'alice', updated_at: extra.updated_at ?? '', chats: [] })

test('local filter matches number, title, labels and skips other qualifiers', () => {
  const issues = [summary('12', { title: 'Dark mode toggle', labels: [{ name: 'bug' }] }), summary('40', { title: 'Docs', assignees: ['bob'] })]
  expect(filterIssues(issues, '#12').map((row) => row.ref.key)).toEqual(['12'])
  expect(filterIssues(issues, 'DARK toggle').map((row) => row.ref.key)).toEqual(['12'])
  expect(filterIssues(issues, 'label:bug').map((row) => row.ref.key)).toEqual(['12'])
  expect(filterIssues(issues, 'is:open bob').map((row) => row.ref.key)).toEqual(['40'])
  expect(filterIssues(issues, '').length).toBe(2)
})

test('row labels', () => {
  const now = Date.parse('2026-12-01T12:00:00Z')
  expect(issueRowMeta(summary('1', { assignees: ['bob'], updated_at: '2026-11-29T12:00:00Z' }), now)).toBe('assigned @bob · 2d')
  expect(issueRowMeta(summary('1', { updated_at: '2026-12-01T11:55:00Z' }), now)).toBe('by @alice · 5m')
  expect(updatedLabel(now - 4 * 60000, now)).toBe('Updated 4 min ago')
  expect(updatedLabel(now - 10000, now)).toBe('Updated just now')
  expect(issueShortLabel(ref('7'), 'ACME/app')).toBe('#7')
  expect(issueShortLabel(ref('7'), 'other/x')).toBe('acme/app#7')
})

const listResult = (issues, extra = {}) => ({ ok: true, value: { repo: { root: '/r', name: 'r', host: 'github.com', repository: 'acme/app', remote: 'origin' }, candidates: [], issues, truncated: false, cached_at_ms: 0, ...extra } })

test('picker falls back from an empty "Assigned to me" to "Open" once, with a note', async () => {
  expect(shouldFallbackToOpen('assigned', '', { issues: [] }, true)).toBe(true)
  expect(shouldFallbackToOpen('assigned', 'x', { issues: [] }, true)).toBe(false)
  expect(shouldFallbackToOpen('open', '', { issues: [] }, true)).toBe(false)
  expect(shouldFallbackToOpen('assigned', '', { issues: [] }, false)).toBe(false)
  const requests = []
  const picker = createRoot(() => createIssuePicker({
    list: (params) => { requests.push(params); return Promise.resolve(params.filter === 'assigned' ? listResult([]) : listResult([summary('3')])) },
    timers: fakeTimers().timers,
  }))
  await picker.load()
  await flush()
  expect(requests.map((row) => row.filter)).toEqual(['assigned', 'open'])
  expect(picker.filter()).toBe('open')
  expect(picker.note()).toBe(ASSIGNED_FALLBACK_NOTE)
  expect(picker.rows().map((row) => row.ref.key)).toEqual(['3'])
  // Choosing "Assigned to me" by hand shows the empty list and no fallback.
  picker.setFilter('assigned')
  await flush()
  expect(picker.filter()).toBe('assigned')
  expect(picker.note()).toBeNull()
  expect(picker.rows()).toEqual([])
  expect(requests.map((row) => row.filter)).toEqual(['assigned', 'open', 'assigned'])
})

test('picker filters locally, then shows the debounced server search; load more and refresh', async () => {
  const clock = fakeTimers()
  const requests = []
  const picker = createRoot(() => createIssuePicker({
    list: (params) => {
      requests.push(params)
      if (params.query) return Promise.resolve(listResult([summary('99', { title: 'Server hit' })]))
      return Promise.resolve(listResult([summary('1', { title: 'Alpha' }), summary('2', { title: 'Beta' })], { truncated: true, cached_at_ms: 5 }))
    },
    timers: clock.timers,
  }))
  await picker.load()
  expect(picker.rows().length).toBe(2)
  picker.setQuery('alp')
  expect(picker.rows().map((row) => row.ref.key)).toEqual(['1'])
  expect(picker.searching()).toBe(true)
  clock.advance(300)
  await flush()
  expect(picker.rows().map((row) => row.ref.key)).toEqual(['99'])
  expect(requests.at(-1)).toMatchObject({ filter: 'assigned', query: 'alp', limit: 50, refresh: false })
  picker.setQuery('')
  expect(picker.rows().length).toBe(2)
  expect(picker.canLoadMore()).toBe(true)
  picker.loadMore()
  await flush()
  expect(requests.at(-1)).toMatchObject({ query: '', limit: 100 })
  picker.refresh()
  await flush()
  expect(requests.at(-1)).toMatchObject({ refresh: true, limit: 100 })
  for (let i = 0; i < 5; i += 1) picker.loadMore()
  expect(picker.limit()).toBe(200)
  picker.setRoot('/other')
  await flush()
  expect(requests.at(-1)).toMatchObject({ root: '/other', limit: 50 })
})

test('picker list errors are kept and retried', async () => {
  const answers = [{ ok: false, error: { code: 'gh_missing', message: 'GitHub CLI not found.' } }, listResult([summary('4')])]
  const picker = createRoot(() => createIssuePicker({ list: () => Promise.resolve(answers.shift()), timers: fakeTimers().timers }))
  await picker.load()
  expect(picker.base()).toMatchObject({ status: 'error', error: { code: 'gh_missing' } })
  picker.retry()
  await flush()
  expect(picker.rows().map((row) => row.ref.key)).toEqual(['4'])
})
