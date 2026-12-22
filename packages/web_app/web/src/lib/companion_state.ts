/// Shared Companion state for the web client: the companions list, the
/// sidecar panel, the full companion view (Revision R2.2) and the crew index
/// behind sidebar chips, "Companions here" and "started by". Lives outside
/// ui/ so the sidebar, chat panes and companion views share one instance
/// without importing each other.

import { createEffect, createMemo, createRoot, createSignal, on, untrack } from 'solid-js'

import {
  MAX_COMPANIONS, activeCompanion, applyCompanion, applyDelete, companionErrorText, deleteCompanion, newConversation,
  parseCompanionList, parseCrewLinks, setActiveCompanion, updateCompanion,
  type Companion, type CompanionPatch, type CompanionsSnapshot, type CrewLink,
} from './companion'
import { setCompanionCount } from './companion_nav'
import { askCompanion, crewFromLinks, fetchCrewIndex, type CrewEntry } from './companion_r2'
import { store } from './store'
import type { RpcEnvelope } from './types'

/// User edits ride the interactive HTTP path; polling shares the websocket.
export const call = (method: string, params: unknown): Promise<RpcEnvelope> => store.workspaceCall(method, params)
const pollCall = (method: string, params: unknown): Promise<RpcEnvelope> => store.client.call(method, params)
const sameJson = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b)
const errorText = (error: unknown, fallback: string) => (error instanceof Error ? error.message : fallback)

/// Older daemons (or paired scopes without chat:read) cannot serve companions.
const UNAVAILABLE_CODES = new Set(['unknown_method', 'method_not_found', 'forbidden', 'insufficient_scope', 'capability_unavailable'])

export type PanelView = 'chat' | 'edit' | 'create'
/// The full-size companion area: the active companion, or the Needs-you list.
export type MainView = 'companion' | 'needs'

function createCompanionState() {
  const [snapshot, setSnapshot] = createSignal<CompanionsSnapshot | null>(null, { equals: sameJson })
  const [unavailable, setUnavailable] = createSignal(false)
  const [loadError, setLoadError] = createSignal<string | null>(null)
  const [panelOpen, setPanelOpen] = createSignal(false)
  const [view, setView] = createSignal<PanelView>('chat')
  const [crew, setCrew] = createSignal<CrewLink[]>([], { equals: sameJson })
  const [saving, setSaving] = createSignal(false)
  const [mainView, setMainView] = createSignal<MainView | null>(null)
  const [crewIndex, setCrewIndex] = createSignal<CrewEntry[]>([], { equals: sameJson })
  /// True once the daemon answered `companion.crew.list`; false means the
  /// index is rebuilt from each companion's `chat.links.list`.
  let crewListSupported: boolean | null = null
  let crewIndexing: Promise<void> | null = null
  let refreshing: Promise<void> | null = null
  let queue: Promise<unknown> = Promise.resolve()

  const companions = () => snapshot()?.companions ?? []
  const active = createMemo<Companion | null>(() => activeCompanion(snapshot()), null, { equals: sameJson })

  /// The workspace holding a companion's thread (the Companions workspace).
  const threadWorkspace = (row: Companion | null | undefined): string => (row?.thread_id ? row.workspace_id : '')

  /// Concurrent callers share one in-flight read.
  const refresh = (): Promise<void> => {
    refreshing ??= readCompanions().finally(() => { refreshing = null })
    return refreshing
  }
  const readCompanions = async () => {
    try {
      const response = await pollCall('companion.list', {})
      const next = parseCompanionList(response)
      if (!next) {
        if (UNAVAILABLE_CODES.has(response.error?.code ?? '')) setUnavailable(true)
        setLoadError(companionErrorText(response, 'Could not load companions'))
        return
      }
      setUnavailable(false)
      setLoadError(null)
      setSnapshot(next)
    } catch (error) {
      setLoadError(errorText(error, 'Could not load companions'))
    }
  }

  /// Serialized mutation; the result is applied locally, then confirmed by a
  /// fresh `companion.list` (the `companions` topic would bring it anyway).
  const mutate = <T,>(run: () => Promise<T>, apply?: (current: CompanionsSnapshot, result: T) => CompanionsSnapshot): Promise<T | null> => {
    const job = queue.then(async () => {
      setSaving(true)
      try {
        const result = await run()
        const current = snapshot()
        if (current && apply) setSnapshot(apply(current, result))
        void refresh()
        return result
      } catch (error) {
        store.setNotice(errorText(error, 'Could not save companions'))
        void refresh()
        return null
      } finally {
        setSaving(false)
      }
    })
    queue = job.catch(() => {})
    return job
  }

  const select = (id: string) => {
    if (snapshot()?.active_id === id) return Promise.resolve(null)
    return mutate(() => setActiveCompanion(call, id), (current, result) => ({ ...current, active_id: result.active_id }))
  }
  const update = (id: string, patch: CompanionPatch) =>
    mutate(() => updateCompanion(call, id, patch), (current, result) => applyCompanion(current, result.revision, result.companion))
  const startNewConversation = (id: string) =>
    mutate(() => newConversation(call, id), (current, result) => applyCompanion(current, result.revision, result.companion))
  const remove = (id: string) =>
    mutate(() => deleteCompanion(call, id), (current, result) => applyDelete(current, result.revision, id))

  const refreshCrew = async () => {
    const companion = active()
    const workspace_id = threadWorkspace(companion)
    if (!companion?.thread_id || !workspace_id) {
      setCrew([])
      return
    }
    try {
      const response = await pollCall('chat.links.list', { workspace_id, parent_thread_id: companion.thread_id })
      if (!response.error && response.ok !== false) setCrew(parseCrewLinks(response))
    } catch {
      // Keep the last crew until the connection recovers.
    }
  }

  /// Crew of every companion (R2.1 `companion.crew.list`, else per-companion
  /// `chat.links.list`). Concurrent callers share one read.
  const refreshCrewIndex = (): Promise<void> => {
    crewIndexing ??= readCrewIndex().finally(() => { crewIndexing = null })
    return crewIndexing
  }
  const readCrewIndex = async () => {
    if (crewListSupported !== false) {
      const result = await fetchCrewIndex(pollCall)
      if (result.status === 'ok') {
        crewListSupported = true
        setCrewIndex(result.value)
        return
      }
      if (result.status === 'unsupported') crewListSupported = false
      else return
    }
    const rows: CrewEntry[] = []
    for (const row of companions()) {
      const workspace_id = threadWorkspace(row)
      if (!row.thread_id || !workspace_id) continue
      try {
        const response = await pollCall('chat.links.list', { workspace_id, parent_thread_id: row.thread_id })
        if (!response.error && response.ok !== false) rows.push(...crewFromLinks(row.id, parseCrewLinks(response)))
      } catch {
        // Skip this companion until the next refresh.
      }
    }
    setCrewIndex(rows)
  }

  // Companion threads never become canvas panes; the panel renders them.
  createEffect(() => {
    const threads = companions().map((row) => ({ workspace_id: threadWorkspace(row), thread_id: row.thread_id }))
    untrack(() => store.setCompanionThreads(threads))
  })
  // Only the open panel streams the active companion's conversation.
  createEffect(() => {
    const companion = active()
    const open = panelOpen() || mainView() === 'companion'
    const workspace_id = threadWorkspace(companion)
    untrack(() => store.setCompanionTarget(open && companion?.thread_id && workspace_id
      ? { workspace_id, thread_id: companion.thread_id }
      : null))
  })
  createEffect(on(() => active()?.id, () => { setCrew([]); if (panelOpen()) void refreshCrew() }, { defer: true }))
  createEffect(() => setCompanionCount(companions().length))
  // Live updates: every companion mutation is published on the `companions` topic.
  createEffect(on(store.companionsRevision, () => { void refresh(); void refreshCrewIndex() }, { defer: true }))
  // A new companion list (ids or threads) re-reads the crew index.
  createEffect(on(() => companions().map((row) => `${row.id}:${row.thread_id}`).join(','), () => { void refreshCrewIndex() }, { defer: true }))

  const open = async (target: PanelView = 'chat') => {
    setView(target)
    setPanelOpen(true)
    if (!snapshot()) await refresh()
    if (view() === 'create' && companions().length >= MAX_COMPANIONS) {
      store.setNotice(`You can have up to ${MAX_COMPANIONS} companions.`)
      setView('chat')
    }
    // First use: no companions yet, so meet one.
    if (snapshot() && companions().length === 0) setView('create')
    void refreshCrew()
  }
  const close = () => {
    setPanelOpen(false)
    setView('chat')
  }

  /// Opens the full view: a companion (made active) or the Needs-you list.
  const openMain = async (target: MainView = 'companion', id?: string) => {
    clearSkillRequest()
    if (!snapshot()) await refresh()
    if (id) void select(id)
    setPanelOpen(false)
    setMainView(target)
    void refreshCrewIndex()
  }
  const closeMain = () => setMainView(null)

  /// A "Using skill" chip's target; the Skills tab takes it once it can show it.
  const [skillRequest, setSkillRequest] = createSignal<{ companion_id: string; name: string } | null>(null)
  const openSkill = async (companion_id: string, name: string) => {
    await openMain('companion', companion_id)
    setSkillRequest({ companion_id, name })
  }
  const clearSkillRequest = () => setSkillRequest(null)

  /// "Asked <Name>" chips per originating chat (this session).
  const [asked, setAsked] = createSignal<Record<string, Array<{ id: string; text: string }>>>({})
  const askedFrom = (workspace_id: string, thread_id: string) => asked()[`${workspace_id}\u0000${thread_id}`] ?? []
  /// @mention: hands a chat's context to a companion's thread (`companion.ask`).
  const ask = async (id: string, text: string, context: { workspace_id: string; thread_id: string }): Promise<boolean> => {
    try {
      await askCompanion(call, id, text, context)
      const key = `${context.workspace_id}\u0000${context.thread_id}`
      setAsked((prev) => ({ ...prev, [key]: [...(prev[key] ?? []), { id, text }] }))
      void refreshCrewIndex()
      return true
    } catch (error) {
      store.setNotice(errorText(error, 'Could not ask the companion'))
      return false
    }
  }

  return {
    snapshot, companions, active, unavailable, loadError, panelOpen, view, setView, crew, saving,
    refresh, refreshCrew, mutate, select, update, startNewConversation, remove, open, close, threadWorkspace,
    mainView, openMain, closeMain, openSkill, skillRequest, clearSkillRequest, crewIndex, refreshCrewIndex, askedFrom, ask,
  }
}

export const companion = createRoot(createCompanionState)

