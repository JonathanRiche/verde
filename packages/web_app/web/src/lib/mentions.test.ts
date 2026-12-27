import { afterAll, describe, expect, test } from 'bun:test'
import createDOMPurify from 'dompurify'
import { JSDOM } from 'jsdom'

import { renderMarkdownWith } from './markdown.ts'
import {
  COMPANIONS_WORKSPACE_ID,
  createRemoteMentionCatalog,
  detectTrigger,
  expandDraftMentions,
  formatPlaceholder,
  formatToken,
  fuzzyScore,
  parseHref,
  parseMentionFragmentHref,
  parseMentions,
  replaceTriggerInDraft,
  searchAndRank,
  splitMentionSegments,
} from './mentions.ts'

const dom = new JSDOM('', { url: 'https://verde.example/' })
const sanitizer = createDOMPurify(dom.window)

afterAll(() => dom.window.close())

describe('detectTrigger', () => {
  test('handles start, mid-draft, punctuation, emails, and formatted tokens', () => {
    const t1 = detectTrigger('@mo', 3)
    expect(t1).toEqual({ at_start: 0, query_start: 1, end: 3, query: 'mo' })

    const t2 = detectTrigger('Ask @fix about it', 8)
    expect(t2).toEqual({ at_start: 4, query_start: 5, end: 8, query: 'fix' })

    const t3 = detectTrigger('(@moss', 6)
    expect(t3).toEqual({ at_start: 1, query_start: 2, end: 6, query: 'moss' })

    // Bare `@` triggers with empty query.
    expect(detectTrigger('@', 1)).toEqual({ at_start: 0, query_start: 1, end: 1, query: '' })

    // Email address does not trigger.
    expect(detectTrigger('user@example.com', 16)).toBeNull()
    // Trailing space clears trigger.
    expect(detectTrigger('@moss ', 6)).toBeNull()
    // Already-formatted mention token does not re-trigger.
    expect(detectTrigger('@[Moss](companion:cmp_1)', 24)).toBeNull()
  })

  test('replaceTriggerInDraft inserts placeholder with single trailing space', () => {
    const trigger = detectTrigger('Ask @mo about it', 7)!
    expect(replaceTriggerInDraft('Ask @mo about it', trigger, '@Moss')).toEqual({
      draft: 'Ask @Moss about it',
      caret: 10,
    })
    const endTrigger = detectTrigger('Ask @mo', 7)!
    expect(replaceTriggerInDraft('Ask @mo', endTrigger, '@Moss')).toEqual({
      draft: 'Ask @Moss ',
      caret: 10,
    })
  })
})

describe('formatToken, parseHref, and parseMentions', () => {
  test('round-trips local and cross-host companions and chats matching client_core', () => {
    const compLocal = formatToken({
      kind: 'companion',
      title: 'Moss',
      companion_id: 'cmp_123',
      workspace_id: COMPANIONS_WORKSPACE_ID,
      thread_id: 'companion-thread-999',
    })
    expect(compLocal).toBe(
      '@[Moss](companion:cmp_123?workspace_id=verde-companions&local_thread_id=companion-thread-999)',
    )

    const compRemote = formatToken({
      kind: 'companion',
      title: 'Juniper',
      companion_id: 'cmp_456',
      workspace_id: COMPANIONS_WORKSPACE_ID,
      thread_id: 'companion-thread-888',
      host: 'rt_mac_mini',
    })
    expect(compRemote).toBe(
      '@[Juniper](companion:cmp_456?workspace_id=verde-companions&local_thread_id=companion-thread-888&host=rt_mac_mini)',
    )

    const chatLocal = formatToken({
      kind: 'chat',
      title: '[WIP] Fix pins',
      workspace_id: 'ws_verde',
      thread_id: 'cli-thread-42',
    })
    expect(chatLocal).toBe('@[\\[WIP\\] Fix pins](chat:ws_verde/cli-thread-42)')

    const chatRemote = formatToken({
      kind: 'chat',
      title: 'Deploy check',
      workspace_id: 'ws_prod',
      thread_id: 'cli-thread-77',
      host: 'Mac Studio',
    })
    expect(chatRemote).toBe('@[Deploy check](chat:ws_prod/cli-thread-77?host=Mac%20Studio)')

    const msg = `Ask ${compLocal} and ${compRemote} about ${chatLocal} plus ${chatRemote}.`
    const parsed = parseMentions(msg)
    expect(parsed).toHaveLength(4)

    expect(parsed[0]!.ref).toEqual({
      kind: 'companion',
      title: 'Moss',
      companion_id: 'cmp_123',
      workspace_id: 'verde-companions',
      thread_id: 'companion-thread-999',
      host: null,
    })
    expect(parsed[1]!.ref.host).toBe('rt_mac_mini')
    expect(parsed[2]!.ref).toEqual({
      kind: 'chat',
      title: '[WIP] Fix pins',
      companion_id: null,
      workspace_id: 'ws_verde',
      thread_id: 'cli-thread-42',
      host: null,
    })
    expect(parsed[3]!.ref.host).toBe('Mac Studio')
  })

  test('collapses whitespace in titles and rejects unsafe or unknown schemes', () => {
    expect(formatPlaceholder('  Fix\n\tpins  ')).toBe('@Fix pins')
    expect(formatPlaceholder('   ')).toBe('@mention')
    expect(
      formatToken({
        kind: 'chat',
        title: 'Line 1\n\tLine 2 \\ [ok]',
        workspace_id: 'ws_1',
        thread_id: 'th_1',
      }),
    ).toBe('@[Line 1 Line 2 \\\\ \\[ok\\]](chat:ws_1/th_1)')

    expect(parseHref('javascript:alert(1)')).toBeNull()
    expect(parseHref('https://example.com')).toBeNull()
    expect(parseHref('chat:ws_1/../secret')).toBeNull()
    expect(parseHref('chat:ws_1/th/extra')).toBeNull()
    expect(parseHref('companion:cmp_1?workspace_id=..')).toBeNull()
  })
})

describe('expandDraftMentions', () => {
  test('replaces placeholders inline and prepends detached chips', () => {
    const expanded = expandDraftMentions('Check with @Moss on @Fix pins please', [
      {
        placeholder: '@Moss',
        ref: {
          kind: 'companion',
          title: 'Moss',
          companion_id: 'cmp_1',
          workspace_id: COMPANIONS_WORKSPACE_ID,
          thread_id: 'companion-thread-1',
        },
      },
      {
        placeholder: '@Fix pins',
        ref: {
          kind: 'chat',
          title: 'Fix pins',
          workspace_id: 'ws_1',
          thread_id: 'th_2',
        },
      },
    ])
    expect(expanded).toBe(
      'Check with @[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=companion-thread-1) on @[Fix pins](chat:ws_1/th_2) please',
    )

    const prepended = expandDraftMentions('Review this thread', [
      {
        placeholder: '@Moss',
        ref: {
          kind: 'companion',
          title: 'Moss',
          companion_id: 'cmp_1',
          workspace_id: COMPANIONS_WORKSPACE_ID,
          thread_id: 'companion-thread-1',
        },
      },
    ])
    expect(prepended).toBe(
      '@[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=companion-thread-1) Review this thread',
    )
  })
})

describe('fuzzyScore and searchAndRank', () => {
  test('scores exact > prefix > substring > subsequence and weights subtitle lower', () => {
    expect(fuzzyScore('', 'Moss', 'Local')).toBe(0)
    const exact = fuzzyScore('moss', 'Moss', '')!
    const prefix = fuzzyScore('mo', 'Moss', '')!
    const substr = fuzzyScore('oss', 'Moss', '')!
    const subseq = fuzzyScore('fp', 'Fix pins', '')!
    const subOnly = fuzzyScore('mac', 'Moss', 'Mac mini')!
    expect(exact).toBe(1000)
    expect(exact).toBeGreaterThan(prefix)
    expect(prefix).toBeGreaterThan(substr)
    expect(subseq).toBeGreaterThan(0)
    expect(subOnly).toBeLessThan(fuzzyScore('mac', 'Mac mini', '')!)
    expect(fuzzyScore('zzz', 'Moss', 'Local')).toBeNull()
  })

  test('orders recently active companions, then recent chats, then files', () => {
    const items = searchAndRank({
      query: '',
      active_host_id: 'local',
      active_host_runtime_id: 'rt_local',
      active_workspace_id: 'ws_1',
      active_thread_id: 'th_current',
      show_host_labels: true,
      companions: [
        { id: 'cmp_old', title: 'Cedar', thread_id: 'ct_old', host_id: 'local', host_runtime_id: 'rt_local', host_label: 'Lightning', last_active_ms: 100 },
        { id: 'cmp_new', title: 'Moss', thread_id: 'ct_new', host_id: 'mac', host_runtime_id: 'rt_mac', host_label: 'Mac mini', last_active_ms: 500 },
      ],
      chats: [
        { workspace_id: 'ws_1', workspace_label: 'verde', thread_id: 'th_current', title: 'Current chat', host_id: 'local', host_runtime_id: 'rt_local', host_label: 'Lightning', last_active_ms: 999 },
        { workspace_id: 'ws_1', workspace_label: 'verde', thread_id: 'th_old', title: 'Old chat', host_id: 'local', host_runtime_id: 'rt_local', host_label: 'Lightning', last_active_ms: 200 },
        { workspace_id: 'ws_2', workspace_label: 'infra', thread_id: 'th_recent', title: 'Fix pins', host_id: 'mac', host_runtime_id: 'rt_mac', host_label: 'Mac mini', last_active_ms: 800 },
        // Companion thread, subagent thread, archived, uncommitted must be filtered out.
        { workspace_id: COMPANIONS_WORKSPACE_ID, workspace_label: 'Companions', thread_id: 'ct_old', title: 'Cedar', last_active_ms: 900 },
        { workspace_id: 'ws_1', workspace_label: 'verde', thread_id: 'subagent:abc', title: 'Worker', last_active_ms: 900 },
        { workspace_id: 'ws_1', workspace_label: 'verde', thread_id: 'th_arch', title: 'Archived', archived: true, last_active_ms: 900 },
        { workspace_id: 'ws_1', workspace_label: 'verde', thread_id: 'th_draft', title: 'Draft', committed: false, last_active_ms: 900 },
      ],
      files: [
        { path: 'src/mentions.zig', relative_path: 'src/mentions.zig', file_name: 'mentions.zig' },
      ],
    })

    expect(items).toHaveLength(5)
    expect(items[0]).toMatchObject({
      kind: 'companion',
      title: 'Moss',
      subtitle: 'Mac mini',
      host: 'rt_mac',
      token: '@[Moss](companion:cmp_new?workspace_id=verde-companions&local_thread_id=ct_new&host=rt_mac)',
    })
    expect(items[1]).toMatchObject({ kind: 'companion', title: 'Cedar', host: null })
    expect(items[2]).toMatchObject({
      kind: 'chat',
      title: 'Fix pins',
      subtitle: 'infra · Mac mini',
      token: '@[Fix pins](chat:ws_2/th_recent?host=rt_mac)',
    })
    expect(items[3]).toMatchObject({ kind: 'chat', title: 'Old chat', host: null })
    expect(items[4]).toMatchObject({
      kind: 'file',
      title: 'mentions.zig',
      subtitle: 'src',
      token: '@src/mentions.zig',
    })
  })

  test('applies empty-query section caps (4 companions, 5 chats, 6 files)', () => {
    const items = searchAndRank({
      query: '',
      companions: Array.from({ length: 6 }, (_, i) => ({ id: `c${i}`, title: `Comp ${i}`, last_active_ms: i })),
      chats: Array.from({ length: 8 }, (_, i) => ({ workspace_id: 'ws', thread_id: `t${i}`, title: `Chat ${i}`, last_active_ms: i })),
      files: Array.from({ length: 9 }, (_, i) => ({ path: `src/f${i}.ts` })),
    })
    expect(items.filter((x) => x.kind === 'companion')).toHaveLength(4)
    expect(items.filter((x) => x.kind === 'chat')).toHaveLength(5)
    expect(items.filter((x) => x.kind === 'file')).toHaveLength(6)
    expect(items).toHaveLength(15)
  })

  test('fuzzy filters across title, workspace, host, and file paths', () => {
    const items = searchAndRank({
      query: 'fp',
      companions: [{ id: 'cmp_1', title: 'Moss', thread_id: 'ct_1', host_label: 'Lightning' }],
      chats: [
        { workspace_id: 'ws_1', workspace_label: 'verde', thread_id: 'th_1', title: 'Fix pins', last_active_ms: 500 },
        { workspace_id: 'ws_1', workspace_label: 'verde', thread_id: 'th_2', title: 'Unrelated', last_active_ms: 900 },
      ],
      files: [{ path: 'src/file_picker.zig', relative_path: 'src/file_picker.zig', file_name: 'file_picker.zig' }],
    })
    expect(items.map((x) => [x.kind, x.title])).toEqual([
      ['chat', 'Fix pins'],
      ['file', 'file_picker.zig'],
    ])
  })
})

describe('markdown mention rendering and sanitization', () => {
  test('renders validated companion and chat mentions as safe fragment links', () => {
    const tokenComp = '@[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1&host=rt_mac)'
    const tokenChat = '@[Fix pins](chat:ws_1/th_2)'
    const html = renderMarkdownWith(sanitizer, `Ask ${tokenComp} about ${tokenChat}.`)

    const doc = new JSDOM(html).window.document
    const links = [...doc.querySelectorAll('a.mention-link')]
    expect(links).toHaveLength(2)
    expect(links[0]!.textContent).toBe('@Moss')
    expect(links[0]!.getAttribute('href')?.startsWith('#verde-mention=')).toBe(true)
    expect(parseMentionFragmentHref(links[0]!.getAttribute('href'), links[0]!.textContent ?? '')).toEqual({
      kind: 'companion',
      title: 'Moss',
      companion_id: 'cmp_1',
      workspace_id: 'verde-companions',
      thread_id: 'ct_1',
      host: 'rt_mac',
    })

    expect(links[1]!.textContent).toBe('@Fix pins')
    expect(parseMentionFragmentHref(links[1]!.getAttribute('href'), links[1]!.textContent ?? '')).toEqual({
      kind: 'chat',
      title: 'Fix pins',
      companion_id: null,
      workspace_id: 'ws_1',
      thread_id: 'th_2',
      host: null,
    })
  })

  test('does not rewrite mentions inside inline code or fenced code blocks', () => {
    const md = [
      'Inline `@[Moss](companion:cmp_1)` stays code.',
      '```',
      '@[Fix pins](chat:ws_1/th_2)',
      '```',
    ].join('\n')
    const html = renderMarkdownWith(sanitizer, md)
    const doc = new JSDOM(html).window.document
    expect(doc.querySelectorAll('a.mention-link')).toHaveLength(0)
    expect(doc.querySelector('code')?.textContent).toBe('@[Moss](companion:cmp_1)')
  })

  test('preserves strict XSS sanitization on malicious mention labels and hrefs', () => {
    const hostile = [
      '@[<img src=x onerror=alert(1)>](companion:cmp_1)',
      '@[Evil](javascript:alert(1))',
      '@[Click](data:text/html,<script>alert(1)</script>)',
    ].join(' ')
    const html = renderMarkdownWith(sanitizer, hostile)
    expect(html.toLowerCase()).not.toContain('javascript:')
    expect(html.toLowerCase()).not.toContain('data:text/html')
    const doc = new JSDOM(html).window.document
    expect(doc.querySelector('img')).toBeNull()
    expect(doc.querySelector('script')).toBeNull()
    for (const el of doc.querySelectorAll('*')) {
      for (const attr of el.attributes) {
        expect(attr.name.toLowerCase().startsWith('on')).toBe(false)
      }
    }
    const links = [...doc.querySelectorAll('a')]
    expect(links.every((a) => !a.getAttribute('href') || a.getAttribute('href')!.startsWith('#verde-mention='))).toBe(true)
  })

  test('splitMentionSegments separates literal text and parsed mentions for user bubbles', () => {
    const segs = splitMentionSegments('Hey @[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1) check @[Fix](chat:ws/t1)!')
    expect(segs.map((s) => (s.kind === 'text' ? s.text : `${s.ref.kind}:${s.ref.title}`))).toEqual([
      'Hey ',
      'companion:Moss',
      ' check ',
      'chat:Fix',
      '!',
    ])
  })

  test('parseMentionFragmentHref rejects lookalike origins and external URLs', () => {
    const frag = '#verde-mention=' + encodeURIComponent('chat:ws_1/th_2')
    const prevLocation = (globalThis as { location?: unknown }).location
    try {
      ;(globalThis as { location?: unknown }).location = { origin: 'https://verde.example' }
      expect(parseMentionFragmentHref(frag)?.thread_id).toBe('th_2')
      expect(parseMentionFragmentHref(`/${frag}`)?.thread_id).toBe('th_2')
      expect(parseMentionFragmentHref(`https://verde.example/${frag}`)?.thread_id).toBe('th_2')
      expect(parseMentionFragmentHref(`https://verde.example/chat${frag}`)?.thread_id).toBe('th_2')
      expect(parseMentionFragmentHref(`https://verde.example.evil.com/${frag}`)).toBeNull()
      expect(parseMentionFragmentHref(`https://evil.com/${frag}`)).toBeNull()

      delete (globalThis as { location?: unknown }).location
      expect(parseMentionFragmentHref(frag)?.thread_id).toBe('th_2')
      expect(parseMentionFragmentHref(`/${frag}`)?.thread_id).toBe('th_2')
      expect(parseMentionFragmentHref(`https://evil.com/${frag}`)).toBeNull()
    } finally {
      if (prevLocation === undefined) delete (globalThis as { location?: unknown }).location
      else (globalThis as { location?: unknown }).location = prevLocation
    }
  })
})

describe('remoteMentionCatalog', () => {
  test('caches companions and chats from paired hosts and ignores offline/403 hosts gracefully', async () => {
    let calls = 0
    const catalog = createRemoteMentionCatalog({
      fetchConnections: async () => ({
        connections: [
          { profile_id: 'mac', label: 'Mac mini', phase: 'ready', ready: true, runtime_id: 'rt_mac', failure: null },
          { profile_id: 'offline', label: 'Offline box', phase: 'offline', ready: false, runtime_id: null, failure: 'unreachable' },
        ],
      }),
      connectionRpc: async (_conn, _rt, method, params) => {
        calls++
        if (method === 'companion.list') {
          return {
            ok: true,
            result: {
              revision: 1,
              active_id: 'cmp_r1',
              companions: [{ id: 'cmp_r1', name: 'Juniper', thread_id: 'ct_r1', workspace_id: COMPANIONS_WORKSPACE_ID, updated_at_ms: 400 }],
            },
          }
        }
        if (method === 'workspace.list') {
          return {
            ok: true,
            result: {
              workspaces: [
                { workspace_id: 'ws_remote', label: 'infra', path: '/srv/infra' },
                { workspace_id: COMPANIONS_WORKSPACE_ID, label: 'Companions', path: '/srv/comp' },
              ],
            },
          }
        }
        if (method === 'chat.thread.list') {
          const wsId = (params as { workspace_id?: string }).workspace_id
          if (wsId === COMPANIONS_WORKSPACE_ID) {
            return { ok: true, result: { threads: [{ local_thread_id: 'ct_r1', title: 'Juniper', last_activity_at: 900 }] } }
          }
          return {
            ok: true,
            result: {
              threads: [{ local_thread_id: 'th_r1', title: 'Deploy fix', last_activity_at: 700, committed: true }],
            },
          }
        }
        return { ok: false, error: { code: 'unknown_method', message: 'nope' } }
      },
      now: () => 10_000,
    })

    const snap = await catalog.refresh()
    expect(snap.hostCount).toBe(2)
    expect(snap.companions).toHaveLength(1)
    expect(snap.companions[0]).toMatchObject({
      id: 'cmp_r1',
      title: 'Juniper',
      host_id: 'mac',
      host_runtime_id: 'rt_mac',
      host_label: 'Mac mini',
      last_active_ms: 900,
    })
    expect(snap.chats).toHaveLength(1)
    expect(snap.chats[0]).toMatchObject({
      workspace_id: 'ws_remote',
      workspace_label: 'infra',
      thread_id: 'th_r1',
      title: 'Deploy fix',
      host_runtime_id: 'rt_mac',
      host_label: 'Mac mini',
    })

    // Second refresh within TTL uses cache without extra RPCs.
    const callsAfterFirst = calls
    await catalog.refresh()
    expect(calls).toBe(callsAfterFirst)
  })
})
