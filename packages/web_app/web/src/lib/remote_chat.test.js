import { describe, expect, test } from 'bun:test'
import { parseCrewLinks } from './companion'
import { companionsHere, crewByWorkspace, crewFromLinks, parseActivity, parseCrewEntries, parseNeedsCards } from './companion_r2'
import { remoteChatNotice, remoteHostName } from './connections'
import { store } from './store.ts'

const RT = '91b7b4b9cce1f8487cb771563096f9fb'
const host = { runtime_id: RT, label: 'Richetech' }
const row = (extra) => ({ companion_id: 'juniper', workspace_id: 'verde', thread_id: 'a', title: 'Fix CI', status: 'running', ...extra })

describe('crew and linked chats on another machine', () => {
  test('every payload shape keeps its host; local rows have none', () => {
    const [remote, local] = parseCrewEntries({ crew: [row({ runtime_id: RT, host_label: 'Richetech' }), row({ thread_id: 'b' })] })
    expect(remote.host).toEqual(host)
    expect(local.host).toBeNull()
    const links = parseCrewLinks({ ok: true, result: { links: [
      { workspace_id: 'verde', local_thread_id: 'a', updated_at_ms: 2, host },
      { workspace_id: 'verde', local_thread_id: 'b', updated_at_ms: 1 },
    ] } })
    expect(links.map((link) => link.host)).toEqual([host, null])
    expect(crewFromLinks('juniper', links).map((entry) => entry.host)).toEqual([host, null])
    const card = { kind: 'approval', id: 'c', companion_id: 'juniper', workspace_id: 'verde', thread_id: 'a' }
    expect(parseNeedsCards({ cards: [{ ...card, runtime_id: RT, host_label: 'Richetech' }, card] }).map((entry) => entry.host)).toEqual([host, null])
    expect(parseActivity({ events: [{ kind: 'remote', runtime_id: RT, host_label: 'Richetech' }] })[0].host).toEqual(host)
  })

  test('a remote chat groups under its machine, not a same-id local workspace', () => {
    const crew = parseCrewEntries({ crew: [row({ runtime_id: RT, host_label: 'Richetech' }), row({ thread_id: 'b' })] })
    expect(crewByWorkspace(crew).map((group) => [group.host?.label ?? group.workspace_id, group.rows.length])).toEqual([['Richetech', 1], ['verde', 1]])
    const companions = [{ id: 'juniper', scope: 'all', scope_workspace_ids: [] }]
    expect(companionsHere(companions, crew, 'verde').here[0].chats).toBe(1)
  })

  test('paired, offline and unpaired machines are named; this host is local', () => {
    const paired = { profile_id: 'p', label: 'Saved name', phase: 'ready', ready: true, runtime_id: RT, failure: null }
    expect(remoteHostName(host, 'local-rt', [paired])).toBe('Richetech')
    expect(remoteHostName(host, 'local-rt', [{ ...paired, ready: false }])).toBe('Richetech')
    expect(remoteHostName(host, 'local-rt', [])).toBe('Richetech')
    // Some cards carry the bare id as the label: use the saved name instead.
    const [bare] = parseNeedsCards({ cards: [{ kind: 'decision', id: 'd', runtime_id: RT, host_label: RT }] })
    expect(remoteHostName(bare.host, 'local-rt', [paired])).toBe('Saved name')
    expect(remoteHostName(bare.host, 'local-rt', [])).toBe('another machine')
    expect(remoteHostName(host, RT)).toBeNull()
    expect(remoteHostName(null, RT)).toBeNull()
  })

  test('opening one names the machine and opens nothing; a local chat still tries this host', async () => {
    const panes = store.openPanes().length
    expect(await store.openChat('verde', 'a', host)).toBe(false)
    expect(store.notice()).toBe(remoteChatNotice('Richetech'))
    expect(store.notice()).toBe('This chat is on Richetech. Open Verde on Richetech to see it.')
    expect(store.openPanes().length).toBe(panes)
  })
})
