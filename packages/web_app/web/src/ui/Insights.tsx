/// Full-canvas Machines & Usage view for the Verde web client.
/// Replaces the workspace canvas cleanly like CompanionMainArea.

import { For, Index, Match, Show, Switch, createEffect, createMemo, createSignal, onCleanup, onMount } from 'solid-js'

import {
  formatCostMicros,
  formatRelativeAge,
  formatSinceDate,
  formatTokens,
  handleInsightsEscape,
  hostStateText,
  insights,
  machineRowKey,
  resolveMachineFilterOptions,
  shouldShowMachineFilter,
  splitCostAmounts,
  totalTokensOf,
  type InsightsSectionTab,
  type MachineOverviewRow,
  type UsageRange,
  type UsageViewMode,
} from '../lib/insights'
import { store } from '../lib/store'
import { providerLabel } from '../lib/web_actions'
import { Icon } from './Icons'
import {
  AccountLimitCard,
  MachineDrilldown,
  MachineRow,
  ResetsAgenda,
  UsageBreakdownTable,
  UsageStackedChart,
} from './InsightsParts'

const VIEW_MODES: Array<{ id: UsageViewMode; label: string }> = [
  { id: 'limits', label: 'Limits' },
  { id: 'tokens', label: 'Tokens' },
  { id: 'cost', label: 'Cost' },
]

const RANGES: Array<{ id: UsageRange; label: string }> = [
  { id: '24h', label: '24h' },
  { id: '7d', label: '7d' },
  { id: '30d', label: '30d' },
  { id: 'all', label: 'All' },
]

const SECTIONS: Array<{ id: InsightsSectionTab; label: string }> = [
  { id: 'machines', label: 'Machines' },
  { id: 'usage', label: 'Usage' },
]

function useWideLayout() {
  const query = typeof window !== 'undefined' ? window.matchMedia('(min-width: 1024px)') : null
  const [wide, setWide] = createSignal(query?.matches ?? true)
  if (query) {
    const onChange = () => setWide(query.matches)
    query.addEventListener('change', onChange)
    onCleanup(() => query.removeEventListener('change', onChange))
  }
  return wide
}

export function InsightsView() {
  const wide = useWideLayout()
  let sectionTablistRef: HTMLDivElement | undefined
  let viewTablistRef: HTMLDivElement | undefined
  let rangeGroupRef: HTMLDivElement | undefined
  let machineSelectRef: HTMLSelectElement | undefined
  let providerSelectRef: HTMLSelectElement | undefined

  onMount(() => {
    const unbindWindow = insights.bindWindowEvents()
    // Capture phase so Escape runs before App.tsx's bubble-phase listener,
    // while yielding to open menus, prefix mode, and any modal above Insights.
    const onKeyDown = (event: KeyboardEvent) => {
      const blocked =
        Boolean(store.prefixMode()) ||
        store.paletteOpen() ||
        store.settingsOpen() ||
        store.workspaceDialogOpen() ||
        store.drawerOpen() ||
        Boolean(
          document.querySelector(
            '[role="menu"], dialog[open], [aria-modal="true"]:not([data-insights-drilldown])',
          ),
        )
      handleInsightsEscape(event, {
        blocked,
        hasDrilldown: Boolean(insights.selectedMachineKey()),
        closeDrilldown: () => insights.setSelectedMachineKey(null),
        closePage: () => insights.close(),
      })
    }
    window.addEventListener('keydown', onKeyDown, true)
    onCleanup(() => {
      unbindWindow()
      window.removeEventListener('keydown', onKeyDown, true)
    })
  })

  const hosts = createMemo(() => insights.machines()?.hosts ?? [])
  const usageData = createMemo(() => insights.usage())
  const filters = () => insights.filters()

  const selectedMachine = createMemo<MachineOverviewRow | null>(() => {
    const key = insights.selectedMachineKey()
    if (!key) return null
    return hosts().find((row) => machineRowKey(row) === key) ?? null
  })

  const selectedMachineMeasured = createMemo(() => {
    const machine = selectedMachine()
    if (!machine) return null
    const list = usageData()?.measured.by_machine ?? []
    return list.find((row) => row.runtime_id === machine.runtime_id || row.label === machine.label) ?? null
  })

  const machineFilterOptions = createMemo(() =>
    resolveMachineFilterOptions(hosts(), usageData()?.hosts ?? [], filters().machine),
  )
  const showMachineFilter = createMemo(() =>
    shouldShowMachineFilter(insights.mode(), machineFilterOptions().length, filters().machine),
  )

  const providerFilterOptions = createMemo(() => {
    const map = new Map<string, string>()
    for (const item of usageData()?.limits ?? []) {
      if (item.provider && !map.has(item.provider)) {
        map.set(item.provider, item.label || providerLabel(item.provider))
      }
    }
    for (const row of usageData()?.measured.by_provider ?? []) {
      if (row.provider && !map.has(row.provider)) {
        map.set(row.provider, providerLabel(row.provider))
      }
    }
    if (filters().provider && !map.has(filters().provider)) {
      map.set(filters().provider, providerLabel(filters().provider))
    }
    return [...map.entries()]
      .map(([id, label]) => ({ id, label }))
      .sort((a, b) => a.label.localeCompare(b.label))
  })

  // Keep native <select> elements synced across background poll option updates.
  createEffect(() => {
    const activeMachine = filters().machine
    showMachineFilter()
    machineFilterOptions()
    if (machineSelectRef && machineSelectRef.value !== activeMachine) {
      machineSelectRef.value = activeMachine
    }
  })
  createEffect(() => {
    const activeProvider = filters().provider
    providerFilterOptions()
    if (providerSelectRef && providerSelectRef.value !== activeProvider) {
      providerSelectRef.value = activeProvider
    }
  })

  const machinesSummary = createMemo(() => {
    const list = hosts()
    const online = list.filter((h) => h.state === 'ok').length
    let working = 0
    let waiting = 0
    for (const h of list) {
      if (h.state === 'ok' && h.metrics?.agents) {
        working += h.metrics.agents.working || 0
        waiting += h.metrics.agents.waiting || 0
      }
    }
    return { total: list.length, online, working, waiting }
  })

  const limitHostNotes = createMemo(() =>
    (usageData()?.hosts ?? []).filter((h) => h.limits_state && h.limits_state !== 'ok'),
  )
  const measuredHostNotes = createMemo(() =>
    (usageData()?.hosts ?? []).filter((h) => h.measured_state && h.measured_state !== 'ok'),
  )

  const freshnessLabel = createMemo(() => {
    if (insights.refreshing() || insights.machinesLoading() || insights.usageLoading()) return 'Updating…'
    const ts = insights.lastUpdatedMs()
    if (!ts) return 'Not loaded yet'
    return `Updated ${formatRelativeAge(ts, insights.nowMs())}`
  })

  const stepSegmented = <T extends string>(
    event: KeyboardEvent,
    items: readonly { id: T }[],
    current: T,
    onChange: (next: T) => void,
    root: HTMLElement | undefined,
    attr: string,
  ) => {
    const idx = items.findIndex((i) => i.id === current)
    const nextIdx =
      event.key === 'ArrowRight'
        ? (idx + 1) % items.length
        : event.key === 'ArrowLeft'
          ? (idx - 1 + items.length) % items.length
          : event.key === 'Home'
            ? 0
            : event.key === 'End'
              ? items.length - 1
              : -1
    if (nextIdx < 0) return
    event.preventDefault()
    const next = items[nextIdx]!.id
    onChange(next)
    root?.querySelector<HTMLElement>(`[${attr}="${next}"]`)?.focus()
  }

  return (
    <div class="insights-ui flex min-h-0 flex-1 flex-col bg-[var(--chat-black)]">
      {/* Header */}
      <header class="flex shrink-0 flex-wrap items-center gap-x-3 gap-y-2 border-b border-[var(--border-muted)] bg-[var(--panel)] px-4 py-3">
        <div class="flex min-w-0 flex-1 items-center gap-2.5">
          <span class="grid h-8 w-8 shrink-0 place-items-center rounded-[7px] bg-[var(--accent-dim)] text-[var(--accent)]" aria-hidden="true">
            <Icon name="gauge" class="h-4 w-4" />
          </span>
          <div class="min-w-0">
            <div class="flex flex-wrap items-center gap-2">
              <h1 class="insights-text truncate text-[16px] font-semibold text-[var(--text)]">
                Machines &amp; Usage
              </h1>
              <Show when={insights.machines()?.restricted || usageData()?.restricted}>
                <span class="insights-pill">local only</span>
              </Show>
            </div>
            <Show when={insights.singleHostCaption()}>
              {(caption) => (
                <p class="insights-text truncate text-[12px] text-[var(--text-muted)]">{caption()}</p>
              )}
            </Show>
          </div>
        </div>

        <div class="flex shrink-0 items-center gap-2">
          <span class="insights-text hidden text-[11.5px] text-[var(--text-subtle)] sm:inline" role="status" aria-live="polite">
            {freshnessLabel()}
          </span>
          <button
            type="button"
            class="flex min-h-[32px] items-center gap-1.5 rounded-[7px] border border-[var(--border-muted)] px-2.5 text-[12px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] disabled:opacity-45 cursor-pointer"
            disabled={insights.refreshing()}
            onClick={() => void insights.refreshAll(true)}
            aria-label="Refresh machines and usage"
          >
            <Icon name="refresh" class={`h-3.5 w-3.5 ${insights.refreshing() ? 'animate-spin' : ''}`} />
            <span>Refresh</span>
          </button>
          <button
            type="button"
            class="grid h-8 w-8 place-items-center rounded-[7px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] cursor-pointer"
            aria-label="Close Machines and Usage"
            title="Close (Esc)"
            onClick={() => insights.close()}
          >
            <Icon name="close" class="h-4 w-4" />
          </button>
        </div>
      </header>

      {/* Narrow-screen section tabs */}
      <Show when={!wide()}>
        <div
          ref={(el) => { sectionTablistRef = el }}
          role="tablist"
          aria-label="Machines and Usage sections"
          class="flex shrink-0 gap-1 border-b border-[var(--border-muted)] bg-[var(--panel)] px-3 pt-1"
          onKeyDown={(e) =>
            stepSegmented(
              e,
              SECTIONS,
              insights.sectionTab(),
              insights.setSectionTab,
              sectionTablistRef,
              'data-insights-section',
            )
          }
        >
          <For each={SECTIONS}>
            {(tab) => (
              <button
                type="button"
                role="tab"
                data-insights-section={tab.id}
                aria-selected={insights.sectionTab() === tab.id}
                tabIndex={insights.sectionTab() === tab.id ? 0 : -1}
                class={`min-h-[38px] border-b-2 px-3 text-[13px] font-medium cursor-pointer ${
                  insights.sectionTab() === tab.id
                    ? 'border-[var(--accent)] text-[var(--text)]'
                    : 'border-transparent text-[var(--text-muted)] hover:text-[var(--text)]'
                }`}
                onClick={() => insights.setSectionTab(tab.id)}
              >
                {tab.label}
              </button>
            )}
          </For>
        </div>
      </Show>

      {/* Main scrollable content */}
      <div class="min-h-0 flex-1 overflow-y-auto px-4 py-5 pb-[calc(1.5rem+var(--safe-bottom))] scrollbar-thin">
        <div class="mx-auto flex w-full max-w-[1120px] flex-col gap-6">
          {/* MACHINES SECTION */}
          <Show when={wide() || insights.sectionTab() === 'machines'}>
            <section aria-labelledby="insights-machines-heading" class="space-y-3">
              <div class="flex flex-wrap items-baseline justify-between gap-2">
                <h2 id="insights-machines-heading" class="insights-section-heading">
                  Machines
                </h2>
                <Show when={machinesSummary().total > 0}>
                  <span class="insights-text text-[12px] text-[var(--text-subtle)]">
                    {machinesSummary().online} of {machinesSummary().total} online
                    <Show when={machinesSummary().working > 0 || machinesSummary().waiting > 0}>
                      {' · '}
                      {machinesSummary().working} working
                      <Show when={machinesSummary().waiting > 0}>, {machinesSummary().waiting} waiting</Show>
                    </Show>
                  </span>
                </Show>
              </div>

              <Show when={insights.machinesError()}>
                <div class="insights-card flex items-center justify-between gap-3 px-4 py-3 text-[12.5px] text-[var(--warning)]" role="alert">
                  <span class="insights-text">{insights.machinesError()}</span>
                  <button
                    type="button"
                    class="rounded-[6px] border border-[var(--border-muted)] px-2.5 py-1 text-[12px] text-[var(--text)] hover:bg-[var(--accent-hover)] cursor-pointer"
                    onClick={() => void insights.loadMachines(true)}
                  >
                    Retry
                  </button>
                </div>
              </Show>

              <Show
                when={hosts().length > 0}
                fallback={
                  <div class="insights-card px-4 py-5 text-[12.5px] text-[var(--text-subtle)] insights-text">
                    {insights.machinesLoading() ? 'Reading machine status…' : 'No machines available yet.'}
                  </div>
                }
              >
                <div class="space-y-2.5">
                  <Index each={hosts()}>
                    {(row) => (
                      <MachineRow
                        row={row()}
                        nowMs={insights.nowMs()}
                        selected={insights.selectedMachineKey() === machineRowKey(row())}
                        onSelect={() => insights.setSelectedMachineKey(machineRowKey(row()))}
                      />
                    )}
                  </Index>
                </div>
              </Show>
            </section>
          </Show>

          {/* USAGE SECTION */}
          <Show when={wide() || insights.sectionTab() === 'usage'}>
            <section aria-labelledby="insights-usage-heading" class="space-y-4">
              <div class="flex flex-wrap items-center justify-between gap-3">
                <h2 id="insights-usage-heading" class="insights-section-heading">
                  Usage
                </h2>

                {/* View switcher: Limits | Tokens | Cost */}
                <div
                  ref={(el) => { viewTablistRef = el }}
                  role="tablist"
                  aria-label="Usage view"
                  class="flex overflow-hidden rounded-[7px] border border-[var(--border-muted)] bg-[var(--panel)]"
                  onKeyDown={(e) =>
                    stepSegmented(
                      e,
                      VIEW_MODES,
                      filters().view,
                      (view) => insights.updateFilters({ view }),
                      viewTablistRef,
                      'data-usage-view',
                    )
                  }
                >
                  <For each={VIEW_MODES}>
                    {(item) => (
                      <button
                        type="button"
                        role="tab"
                        data-usage-view={item.id}
                        aria-selected={filters().view === item.id}
                        tabIndex={filters().view === item.id ? 0 : -1}
                        class={`min-h-[32px] px-3 text-[12.5px] font-medium cursor-pointer ${
                          filters().view === item.id
                            ? 'bg-[var(--accent-dim)] text-[var(--accent)]'
                            : 'text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]'
                        }`}
                        onClick={() => insights.updateFilters({ view: item.id })}
                      >
                        {item.label}
                      </button>
                    )}
                  </For>
                </div>
              </div>

              {/* Filter bar */}
              <div class="flex flex-wrap items-center gap-2">
                <Show when={showMachineFilter()}>
                  <label class="flex items-center gap-1.5 text-[12px] text-[var(--text-subtle)]">
                    <span>Machine</span>
                    <select
                      ref={(el) => { machineSelectRef = el }}
                      aria-label="Filter by machine"
                      class="insights-select"
                      value={filters().machine}
                      onChange={(e) => insights.updateFilters({ machine: e.currentTarget.value })}
                    >
                      <option value="" selected={filters().machine === ''}>All machines</option>
                      <Index each={machineFilterOptions()}>
                        {(opt) => (
                          <option value={opt().id} selected={filters().machine === opt().id}>
                            {opt().label}
                          </option>
                        )}
                      </Index>
                    </select>
                  </label>
                </Show>

                <label class="flex items-center gap-1.5 text-[12px] text-[var(--text-subtle)]">
                  <span>Provider</span>
                  <select
                    ref={(el) => { providerSelectRef = el }}
                    aria-label="Filter by provider"
                    class="insights-select"
                    value={filters().provider}
                    onChange={(e) => insights.updateFilters({ provider: e.currentTarget.value })}
                  >
                    <option value="" selected={filters().provider === ''}>All providers</option>
                    <Index each={providerFilterOptions()}>
                      {(opt) => (
                        <option value={opt().id} selected={filters().provider === opt().id}>
                          {opt().label}
                        </option>
                      )}
                    </Index>
                  </select>
                </label>

                <Show when={filters().model}>
                  <span class="insights-pill flex items-center gap-1.5 py-1 text-[11.5px]">
                    <span class="mono insights-text">{filters().model}</span>
                    <button
                      type="button"
                      class="text-[var(--text-subtle)] hover:text-[var(--text)] cursor-pointer"
                      aria-label="Clear model filter"
                      onClick={() => insights.updateFilters({ model: '' })}
                    >
                      ×
                    </button>
                  </span>
                </Show>

                {/* Range selector (Tokens & Cost views only) */}
                <Show when={filters().view !== 'limits'}>
                  <div
                    ref={(el) => { rangeGroupRef = el }}
                    role="radiogroup"
                    aria-label="Time range"
                    class="ml-auto flex overflow-hidden rounded-[7px] border border-[var(--border-muted)] bg-[var(--panel)]"
                    onKeyDown={(e) =>
                      stepSegmented(
                        e,
                        RANGES,
                        filters().range,
                        (range) => insights.updateFilters({ range }),
                        rangeGroupRef,
                        'data-usage-range',
                      )
                    }
                  >
                    <For each={RANGES}>
                      {(opt) => (
                        <button
                          type="button"
                          role="radio"
                          data-usage-range={opt.id}
                          aria-checked={filters().range === opt.id}
                          tabIndex={filters().range === opt.id ? 0 : -1}
                          class={`min-h-[30px] px-2.5 text-[12px] cursor-pointer ${
                            filters().range === opt.id
                              ? 'bg-[var(--accent-dim)] text-[var(--accent)]'
                              : 'text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)]'
                          }`}
                          onClick={() => insights.updateFilters({ range: opt.id })}
                        >
                          {opt.label}
                        </button>
                      )}
                    </For>
                  </div>
                </Show>
              </div>

              <Show when={insights.usageError()}>
                <div class="insights-card flex items-center justify-between gap-3 px-4 py-3 text-[12.5px] text-[var(--warning)]" role="alert">
                  <span class="insights-text">{insights.usageError()}</span>
                  <button
                    type="button"
                    class="rounded-[6px] border border-[var(--border-muted)] px-2.5 py-1 text-[12px] text-[var(--text)] hover:bg-[var(--accent-hover)] cursor-pointer"
                    onClick={() => void insights.loadUsage(filters().view === 'limits' ? 'limits' : 'measured', true)}
                  >
                    Retry
                  </button>
                </div>
              </Show>

              <Switch>
                {/* LIMITS VIEW */}
                <Match when={filters().view === 'limits'}>
                  <div class="space-y-4">
                    <Show when={limitHostNotes().length > 0}>
                      <div class="space-y-1.5">
                        <Index each={limitHostNotes()}>
                          {(h) => (
                            <div class="insights-card flex flex-wrap items-center justify-between gap-2 px-3.5 py-2 text-[12px] text-[var(--text-muted)]">
                              <span class="insights-text font-medium text-[var(--text)]">{h().label}</span>
                              <span class="insights-text">
                                {hostStateText(h().limits_state, {
                                  message: h().limits_message,
                                  lastOkMs: h().last_ok_ms,
                                  nowMs: insights.nowMs(),
                                })}
                              </span>
                            </div>
                          )}
                        </Index>
                      </div>
                    </Show>

                    <ResetsAgenda limits={usageData()?.limits ?? []} nowMs={insights.nowMs()} />

                    <Show
                      when={(usageData()?.limits?.length ?? 0) > 0}
                      fallback={
                        <div class="insights-card px-4 py-6 text-center text-[13px] text-[var(--text-subtle)] insights-text">
                          {insights.limitsLoading()
                            ? 'Reading plan limits…'
                            : limitHostNotes().length > 0
                              ? hostStateText(limitHostNotes()[0]!.limits_state, {
                                  message: limitHostNotes()[0]!.limits_message,
                                  nowMs: insights.nowMs(),
                                })
                              : 'No provider plan limits reported.'}
                        </div>
                      }
                    >
                      <div class="grid grid-cols-1 gap-3 md:grid-cols-2">
                        <Index each={usageData()!.limits}>
                          {(account) => <AccountLimitCard account={account()} nowMs={insights.nowMs()} />}
                        </Index>
                      </div>
                    </Show>
                  </div>
                </Match>

                {/* TOKENS VIEW */}
                <Match when={filters().view === 'tokens'}>
                  <MeasuredTokensView
                    notes={measuredHostNotes()}
                    onSelectModel={(provider, model) =>
                      insights.updateFilters({
                        provider,
                        model: filters().model === model ? '' : model,
                      })
                    }
                    onSelectMachine={(runtimeId) => insights.setSelectedMachineKey(runtimeId)}
                  />
                </Match>

                {/* COST VIEW */}
                <Match when={filters().view === 'cost'}>
                  <MeasuredCostView
                    notes={measuredHostNotes()}
                    onSelectModel={(provider, model) =>
                      insights.updateFilters({
                        provider,
                        model: filters().model === model ? '' : model,
                      })
                    }
                    onSelectMachine={(runtimeId) => insights.setSelectedMachineKey(runtimeId)}
                  />
                </Match>
              </Switch>
            </section>
          </Show>
        </div>
      </div>

      {/* Machine drilldown sheet (non-keyed so 10s polls update in place without remounting) */}
      <Show when={selectedMachine()}>
        {(row) => (
          <MachineDrilldown
            row={row()}
            limits={usageData()?.limits ?? []}
            measuredRow={selectedMachineMeasured()}
            nowMs={insights.nowMs()}
            isOwner={insights.mode() === 'owner_fleet' || insights.mode() === 'legacy_single'}
            onClose={() => insights.setSelectedMachineKey(null)}
            onOpenChats={() => insights.close()}
            onManagePairing={() => {
              insights.close()
              store.setSettingsOpen(true)
            }}
          />
        )}
      </Show>
    </div>
  )
}

// ---- Tokens subview ---------------------------------------------------------

function MeasuredTokensView(props: {
  notes: readonly { label: string; measured_state: string; measured_message?: string | null; last_ok_ms?: number | null }[]
  onSelectModel: (provider: string, model: string) => void
  onSelectMachine: (runtimeId: string) => void
}) {
  const measured = () => insights.usage()?.measured
  const totals = () => measured()?.totals
  const filters = () => insights.filters()

  const coverageText = createMemo(() => {
    const m = measured()
    if (!m) return ''
    const parts: string[] = [
      `Measured since ${formatSinceDate(m.since_ms, insights.nowMs())} · Terminal sessions aren't included.`,
    ]
    if (m.totals.turns > 0) {
      parts.push(`${m.totals.turns_measured} of ${m.totals.turns} turns reported tokens`)
      if (m.totals.turns_partial > 0) {
        parts.push(`${m.totals.turns_partial} partial`)
      }
    }
    if (m.hosts_total > 1 && m.hosts_reporting < m.hosts_total) {
      parts.push(`${m.hosts_reporting} of ${m.hosts_total} machines reporting`)
    }
    return parts.join(' · ')
  })

  return (
    <div class="space-y-4">
      <Show when={props.notes.length > 0}>
        <div class="space-y-1.5">
          <Index each={props.notes}>
            {(h) => (
              <div class="insights-card flex flex-wrap items-center justify-between gap-2 px-3.5 py-2 text-[12px] text-[var(--text-muted)]">
                <span class="insights-text font-medium text-[var(--text)]">{h().label}</span>
                <span class="insights-text">
                  {hostStateText(h().measured_state, {
                    message: h().measured_message,
                    lastOkMs: h().last_ok_ms,
                    nowMs: insights.nowMs(),
                  })}
                </span>
              </div>
            )}
          </Index>
        </div>
      </Show>

      <Show
        when={insights.measuredReady() && measured() && totals()}
        fallback={
          <div class="insights-card px-4 py-6 text-center text-[13px] text-[var(--text-subtle)] insights-text">
            {insights.measuredLoading()
              ? 'Reading measured tokens…'
              : insights.measuredError()
                ? 'Could not load measured token data for this range.'
                : 'No measured token data available.'}
          </div>
        }
      >
        <p class="insights-text text-[12px] text-[var(--text-muted)]">{coverageText()}</p>

        {/* Headline totals */}
        <div class="grid grid-cols-2 gap-2.5 sm:grid-cols-3 lg:grid-cols-6">
          <StatTile label="Total tokens" value={formatTokens(totalTokensOf(totals()!))} emphasis />
          <StatTile label="Input" value={formatTokens(totals()!.input)} />
          <StatTile label="Output" value={formatTokens(totals()!.output)} />
          <StatTile label="Cache read" value={formatTokens(totals()!.cache_read)} />
          <StatTile label="Cache write" value={formatTokens(totals()!.cache_write)} />
          <StatTile label="Reasoning" value={formatTokens(totals()!.reasoning)} sub="inside output" />
        </div>

        <Show
          when={totals()!.turns > 0}
          fallback={
            <div class="insights-card px-4 py-5 text-[12.5px] text-[var(--text-subtle)] insights-text">
              Nothing measured yet in this range. Measured since {formatSinceDate(measured()!.since_ms, insights.nowMs())}. Terminal sessions aren't included.
            </div>
          }
        >
          <UsageStackedChart series={measured()!.series} range={filters().range} mode="tokens" />

          <UsageBreakdownTable
            mode="tokens"
            byProvider={measured()!.by_provider}
            byModel={measured()!.by_model}
            byMachine={measured()!.by_machine}
            selectedProvider={filters().provider}
            selectedModel={filters().model}
            onSelectModel={props.onSelectModel}
            onSelectMachine={props.onSelectMachine}
          />
        </Show>
      </Show>
    </div>
  )
}

// ---- Cost subview -----------------------------------------------------------

function MeasuredCostView(props: {
  notes: readonly { label: string; measured_state: string; measured_message?: string | null; last_ok_ms?: number | null }[]
  onSelectModel: (provider: string, model: string) => void
  onSelectMachine: (runtimeId: string) => void
}) {
  const measured = () => insights.usage()?.measured
  const totals = () => measured()?.totals
  const filters = () => insights.filters()
  const costs = createMemo(() => splitCostAmounts(totals()?.cost))

  const turnsWithoutCost = createMemo(() => {
    const t = totals()
    if (!t) return 0
    return Math.max(0, (t.turns || 0) - (t.turns_with_cost || 0))
  })

  const accountsWithSpend = createMemo(() =>
    (insights.usage()?.limits ?? []).filter((item) => item.credits != null),
  )

  return (
    <div class="space-y-4">
      <Show when={props.notes.length > 0}>
        <div class="space-y-1.5">
          <Index each={props.notes}>
            {(h) => (
              <div class="insights-card flex flex-wrap items-center justify-between gap-2 px-3.5 py-2 text-[12px] text-[var(--text-muted)]">
                <span class="insights-text font-medium text-[var(--text)]">{h().label}</span>
                <span class="insights-text">
                  {hostStateText(h().measured_state, {
                    message: h().measured_message,
                    lastOkMs: h().last_ok_ms,
                    nowMs: insights.nowMs(),
                  })}
                </span>
              </div>
            )}
          </Index>
        </div>
      </Show>

      <Show
        when={insights.measuredReady() && measured() && totals()}
        fallback={
          <div class="insights-card px-4 py-6 text-center text-[13px] text-[var(--text-subtle)] insights-text">
            {insights.measuredLoading()
              ? 'Reading measured cost…'
              : insights.measuredError()
                ? 'Could not load measured cost data for this range.'
                : 'No measured cost data available.'}
          </div>
        }
      >
        {/* Persistent "Not a bill" + coverage note */}
        <div class="flex flex-wrap items-baseline justify-between gap-2 text-[12px] text-[var(--text-muted)]">
          <span class="insights-text">
            <strong class="font-semibold text-[var(--text)]">Not a bill.</strong>{' '}
            Verde shows only costs supplied by each provider; reported and estimated amounts are never added together.
          </span>
          <span class="insights-text text-[var(--text-subtle)]">
            <Show
              when={totals()!.turns > 0}
              fallback={`Measured since ${formatSinceDate(measured()!.since_ms, insights.nowMs())}.`}
            >
              {turnsWithoutCost() > 0
                ? `${turnsWithoutCost()} of ${totals()!.turns} turns have no cost`
                : `All ${totals()!.turns} turns reported cost`}
            </Show>
          </span>
        </div>

        {/* Separate Estimated and Reported figures */}
        <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <div class="insights-card p-4">
            <div class="text-[11px] font-semibold tracking-wider text-[var(--text-subtle)] uppercase">
              Estimated
            </div>
            <div class="mono insights-text mt-1 text-[22px] font-semibold text-[var(--text)]">
              <Show
                when={costs().estimated.length > 0}
                fallback={<span class="text-[14px] font-normal text-[var(--text-subtle)]">No estimated cost</span>}
              >
                {costs().estimated.map((c) => formatCostMicros(c.micros, c.currency)).join(' · ')}
              </Show>
            </div>
            <p class="insights-text mt-1 text-[11.5px] text-[var(--text-subtle)]">
              Provider-estimated turn cost (e.g. Claude, OpenCode, Pi).
            </p>
          </div>

          <div class="insights-card p-4">
            <div class="text-[11px] font-semibold tracking-wider text-[var(--text-subtle)] uppercase">
              Reported
            </div>
            <div class="mono insights-text mt-1 text-[22px] font-semibold text-[var(--text)]">
              <Show
                when={costs().reported.length > 0}
                fallback={<span class="text-[14px] font-normal text-[var(--text-subtle)]">No reported cost</span>}
              >
                {costs().reported.map((c) => formatCostMicros(c.micros, c.currency)).join(' · ')}
              </Show>
            </div>
            <p class="insights-text mt-1 text-[11.5px] text-[var(--text-subtle)]">
              Provider-reported charge, kept separate from estimates.
            </p>
          </div>
        </div>

        <Show
          when={totals()!.turns > 0}
          fallback={
            <div class="insights-card px-4 py-5 text-[12.5px] text-[var(--text-subtle)] insights-text">
              Nothing measured yet in this range. Measured since {formatSinceDate(measured()!.since_ms, insights.nowMs())}. Terminal sessions aren't included.
            </div>
          }
        >
          <UsageStackedChart
            series={measured()!.series}
            range={filters().range}
            mode="cost"
            currency={costs().estimated[0]?.currency ?? costs().reported[0]?.currency ?? 'USD'}
          />

          <UsageBreakdownTable
            mode="cost"
            byProvider={measured()!.by_provider}
            byModel={measured()!.by_model}
            byMachine={measured()!.by_machine}
            selectedProvider={filters().provider}
            selectedModel={filters().model}
            onSelectModel={props.onSelectModel}
            onSelectMachine={props.onSelectMachine}
          />
        </Show>

        {/* Provider credits live under their own Account spend heading, never added to turn cost */}
        <Show when={accountsWithSpend().length > 0}>
          <section class="insights-card p-4">
            <div class="flex items-center justify-between gap-2">
              <h3 class="insights-section-heading">Account spend</h3>
              <button
                type="button"
                class="text-[12px] text-[var(--accent)] hover:underline cursor-pointer"
                onClick={() => insights.updateFilters({ view: 'limits' })}
              >
                View in Limits
              </button>
            </div>
            <p class="insights-text mt-1 text-[11.5px] text-[var(--text-subtle)]">
              Account-level credits and spend caps reported by providers, shown separately from measured turns.
            </p>
            <div class="mt-3 grid grid-cols-1 gap-2.5 sm:grid-cols-2">
              <Index each={accountsWithSpend()}>
                {(acct) => <AccountLimitCard account={acct()} nowMs={insights.nowMs()} compact />}
              </Index>
            </div>
          </section>
        </Show>
      </Show>
    </div>
  )
}

function StatTile(props: { label: string; value: string; sub?: string; emphasis?: boolean }) {
  return (
    <div class="insights-stat-box">
      <div class="text-[11px] text-[var(--text-subtle)]">{props.label}</div>
      <div
        class={`mono insights-text mt-0.5 font-semibold ${
          props.emphasis ? 'text-[18px] text-[var(--text)]' : 'text-[15px] text-[var(--text)]'
        }`}
      >
        {props.value}
      </div>
      <Show when={props.sub}>
        <div class="insights-text text-[10.5px] text-[var(--text-subtle)]">{props.sub}</div>
      </Show>
    </div>
  )
}
