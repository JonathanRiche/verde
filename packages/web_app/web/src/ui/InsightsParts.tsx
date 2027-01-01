/// Reusable quiet instrument-panel parts for the Machines & Usage view.

import { For, Index, Show, createEffect, createMemo, createSignal, onCleanup, onMount } from 'solid-js'

import {
  computeWindowPresentation,
  formatBucketLabel,
  formatBytes,
  formatClockTime,
  formatCostMicros,
  formatCountdown,
  formatMajorCurrency,
  formatRelativeAge,
  formatResetTime,
  formatTokens,
  groupResetsAgenda,
  hostStateText,
  machineRowKey,
  meterTone,
  splitCostAmounts,
  totalTokensOf,
  type CostAmount,
  type MachineOverviewRow,
  type MachineUsageRow,
  type MergedAccountLimit,
  type ModelUsageRow,
  type ProviderUsageRow,
  type ResetAgendaItem,
  type UsageCredits,
  type UsageRange,
  type UsageSeriesPoint,
  type UsageWindow,
} from '../lib/insights'
import { providerLabel } from '../lib/web_actions'
import { Icon, ProviderGlyph } from './Icons'

// Muted instrument palette for stacked provider bars (theme-token derived).
const PROVIDER_COLOR_MAP: Record<string, string> = {
  claude: 'var(--accent)',
  codex: 'var(--time)',
  opencode: 'var(--md-h2)',
  pi: 'var(--md-h3)',
  fx: 'var(--tok-string)',
  antigravity: 'var(--md-link)',
  grok: 'var(--warning)',
  muse: 'var(--text-muted)',
  cursor: 'var(--text-subtle)',
}

const FALLBACK_SERIES_COLORS = [
  'var(--accent)',
  'var(--time)',
  'var(--md-h2)',
  'var(--md-h3)',
  'var(--tok-string)',
  'var(--text-muted)',
]

export function providerChartColor(provider: string, index = 0): string {
  const key = provider.toLowerCase()
  return PROVIDER_COLOR_MAP[key] ?? FALLBACK_SERIES_COLORS[index % FALLBACK_SERIES_COLORS.length]!
}

function displayProviderName(provider: string): string {
  if (provider === 'other') return 'Other'
  return providerLabel(provider)
}

// ---- Thin resource meter ----------------------------------------------------

export function ResourceMeter(props: {
  label: string
  valueText: string
  detailText?: string
  percent: number | null
  ariaText: string
  tone: 'normal' | 'critical'
}) {
  const widthPct = () => {
    if (props.percent === null || !Number.isFinite(props.percent)) return 0
    return Math.max(0, Math.min(100, props.percent))
  }
  return (
    <div class="min-w-0">
      <div class="flex items-baseline justify-between gap-2 text-[11.5px] leading-tight">
        <span class="text-[var(--text-subtle)]">{props.label}</span>
        <span class="mono insights-text truncate font-medium text-[var(--text)]">{props.valueText}</span>
      </div>
      <div
        role="meter"
        aria-label={props.label}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={props.percent !== null ? Math.round(widthPct()) : undefined}
        aria-valuetext={props.ariaText}
        class="insights-meter-track mt-1"
      >
        <div
          class={`insights-meter-fill ${props.tone === 'critical' ? 'insights-meter-critical' : 'insights-meter-neutral'}`}
          style={{ width: `${widthPct()}%` }}
        />
      </div>
      <Show when={props.detailText}>
        <div class="insights-text mt-0.5 truncate text-[10.5px] text-[var(--text-subtle)]">{props.detailText}</div>
      </Show>
    </div>
  )
}

// ---- Machine row ------------------------------------------------------------

function agentsSummaryText(row: MachineOverviewRow): { text: string; active: boolean; queued: number; uncertain: boolean } {
  const agents = row.metrics?.agents
  if (!agents) return { text: 'No agent data', active: false, queued: 0, uncertain: false }
  const working = agents.working || 0
  const waiting = agents.waiting || 0
  const queued = agents.queued || 0
  const uncertain = agents.terminal_known === false
  if (working === 0 && waiting === 0) {
    return {
      text: uncertain ? 'At least 0 active' : 'Idle',
      active: false,
      queued,
      uncertain,
    }
  }
  const parts: string[] = []
  if (working > 0) parts.push(`${working} working`)
  if (waiting > 0) parts.push(`${waiting} waiting`)
  const prefix = uncertain ? 'At least ' : ''
  return {
    text: `${prefix}${parts.join(' · ')}`,
    active: true,
    queued,
    uncertain,
  }
}

function primaryDisk(row: MachineOverviewRow) {
  const disks = row.metrics?.disks ?? []
  return disks.find((d) => d.id === 'home') ?? disks[0] ?? null
}

export function MachineRow(props: {
  row: MachineOverviewRow
  nowMs: number
  selected: boolean
  onSelect: () => void
}) {
  const isOk = () => props.row.state === 'ok'
  const metrics = () => props.row.metrics ?? null
  const stateLine = () =>
    hostStateText(props.row.state, {
      message: props.row.message,
      lastOkMs: props.row.last_ok_ms,
      sampledAtMs: props.row.sampled_at_ms ?? props.row.metrics?.sampled_at_ms ?? null,
      nowMs: props.nowMs,
    })

  const cpuPct = () => {
    const cpu = metrics()?.cpu
    if (!cpu || !Number.isFinite(cpu.used_percent)) return null
    return Math.max(0, Math.min(100, cpu.used_percent))
  }
  const memStats = () => {
    const mem = metrics()?.memory
    if (!mem || !mem.total_bytes || mem.total_bytes <= 0) return null
    const pct = Math.max(0, Math.min(100, (mem.used_bytes / mem.total_bytes) * 100))
    const avail = typeof mem.available_bytes === 'number'
      ? mem.available_bytes
      : Math.max(0, mem.total_bytes - mem.used_bytes)
    return {
      pct,
      used: formatBytes(mem.used_bytes),
      total: formatBytes(mem.total_bytes),
      avail: formatBytes(avail),
      limited: Boolean(mem.limited),
    }
  }
  const diskStats = () => {
    const disk = primaryDisk(props.row)
    if (!disk || !disk.total_bytes || disk.total_bytes <= 0) return null
    const freePct = Math.max(0, Math.min(100, (disk.available_bytes / disk.total_bytes) * 100))
    const usedPct = 100 - freePct
    return {
      label: disk.label || 'Disk',
      freePct,
      usedPct,
      free: formatBytes(disk.available_bytes),
      total: formatBytes(disk.total_bytes),
    }
  }
  const agents = () => agentsSummaryText(props.row)

  // Collapsed single-line layout for non-ok hosts (offline, needs_update, etc.)
  return (
    <Show
      when={isOk()}
      fallback={
        <div
          class={`insights-card flex flex-wrap items-center gap-x-3 gap-y-1.5 px-3.5 py-2.5 ${
            props.selected ? 'border-[var(--accent)]' : ''
          }`}
        >
          <button
            type="button"
            class="flex min-w-0 flex-1 items-center gap-2.5 text-left cursor-pointer"
            onClick={props.onSelect}
          >
            <span class="h-2 w-2 shrink-0 rounded-full bg-[var(--text-subtle)]" aria-hidden="true" />
            <span class="insights-text truncate text-[13.5px] font-medium text-[var(--text)]">{props.row.label}</span>
            <Show when={props.row.local}>
              <span class="insights-pill">this machine</span>
            </Show>
            <span class="insights-text min-w-0 flex-1 truncate text-[12px] text-[var(--text-muted)]">
              {stateLine()}
            </span>
          </button>
          <Show when={metrics()}>
            {(cached) => (
              <span class="mono insights-text shrink-0 text-[11px] text-[var(--text-subtle)]">
                {cached().cpu ? `CPU ${Math.round(cached().cpu!.used_percent)}%` : 'CPU —'}
                {' · '}
                {cached().memory ? `RAM ${formatBytes(cached().memory!.used_bytes)}/${formatBytes(cached().memory!.total_bytes)}` : 'RAM —'}
                {props.row.sampled_at_ms ? ` · ${formatClockTime(props.row.sampled_at_ms)}` : ''}
              </span>
            )}
          </Show>
          <Show when={props.row.pending}>
            <span class="text-[11px] text-[var(--text-subtle)]">checking…</span>
          </Show>
        </div>
      }
    >
      <div
        class={`insights-card px-3.5 py-3 transition-colors hover:border-[var(--border)] ${
          props.selected ? 'border-[var(--accent)] bg-[var(--panel-alt)]' : ''
        }`}
      >
        <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
          <button
            type="button"
            class="flex min-w-[140px] flex-1 items-center gap-2 text-left cursor-pointer"
            onClick={props.onSelect}
            aria-label={`Inspect ${props.row.label}`}
          >
            <span class="h-2 w-2 shrink-0 rounded-full bg-[var(--accent)]" aria-hidden="true" />
            <span class="insights-text truncate text-[14px] font-medium text-[var(--text)]">{props.row.label}</span>
            <Show when={props.row.local}>
              <span class="insights-pill">this machine</span>
            </Show>
            <Show when={props.row.stale}>
              <span class="insights-pill insights-pill-warn">
                stale{props.row.sampled_at_ms ? ` · ${formatClockTime(props.row.sampled_at_ms)}` : ''}
              </span>
            </Show>
            <Show when={props.row.pending}>
              <span class="text-[11px] text-[var(--text-subtle)]">updating…</span>
            </Show>
          </button>

          <div class="flex shrink-0 items-center gap-2">
            <span
              class={`insights-agents-chip insights-text ${
                agents().active ? 'insights-agents-active' : 'insights-agents-idle'
              }`}
              title={
                agents().uncertain
                  ? 'Terminal foreground agent liveness is not verified on this OS'
                  : undefined
              }
            >
              {agents().text}
              <Show when={agents().queued > 0}>
                <span class="text-[var(--text-subtle)]"> · {agents().queued} queued</span>
              </Show>
            </span>
            <button
              type="button"
              class="grid h-7 w-7 place-items-center rounded-[6px] text-[var(--text-subtle)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] cursor-pointer"
              aria-label={`Details for ${props.row.label}`}
              onClick={props.onSelect}
            >
              <Icon name="chevron" class="h-4 w-4" />
            </button>
          </div>
        </div>

        <div class="mt-2.5 grid grid-cols-1 gap-3 sm:grid-cols-3">
          <ResourceMeter
            label="CPU"
            valueText={cpuPct() !== null ? `${Math.round(cpuPct()!)}%` : 'Unavailable'}
            detailText={metrics()?.cpu?.cores ? `${metrics()!.cpu!.cores} cores` : undefined}
            percent={cpuPct()}
            ariaText={
              cpuPct() !== null
                ? `${Math.round(cpuPct()!)}% CPU${metrics()?.cpu?.cores ? ` across ${metrics()!.cpu!.cores} cores` : ''}`
                : 'CPU unavailable'
            }
            tone={cpuPct() !== null ? meterTone('cpu', cpuPct()!) : 'normal'}
          />
          <ResourceMeter
            label="Memory"
            valueText={memStats() ? `${memStats()!.used} / ${memStats()!.total}` : 'Unavailable'}
            detailText={
              memStats()
                ? `${memStats()!.avail} available${memStats()!.limited ? ' · limited' : ''}`
                : undefined
            }
            percent={memStats()?.pct ?? null}
            ariaText={
              memStats()
                ? `${memStats()!.used} of ${memStats()!.total} memory used, ${memStats()!.avail} available`
                : 'Memory unavailable'
            }
            tone={memStats() ? meterTone('memory', memStats()!.pct) : 'normal'}
          />
          <ResourceMeter
            label={diskStats()?.label ?? 'Disk'}
            valueText={diskStats() ? `${diskStats()!.free} free` : 'Unavailable'}
            detailText={diskStats() ? `of ${diskStats()!.total} (${Math.round(diskStats()!.freePct)}% free)` : undefined}
            percent={diskStats()?.usedPct ?? null}
            ariaText={
              diskStats()
                ? `${diskStats()!.free} free of ${diskStats()!.total} (${Math.round(diskStats()!.freePct)}% free)`
                : 'Disk unavailable'
            }
            tone={diskStats() ? meterTone('disk', diskStats()!.freePct) : 'normal'}
          />
        </div>
      </div>
    </Show>
  )
}

// ---- Machine drilldown sheet ------------------------------------------------

export function MachineDrilldown(props: {
  row: MachineOverviewRow
  limits: MergedAccountLimit[]
  measuredRow: MachineUsageRow | null
  nowMs: number
  isOwner: boolean
  onClose: () => void
  onOpenChats: () => void
  onManagePairing: () => void
}) {
  let panelRef: HTMLDivElement | undefined
  let closeBtnRef: HTMLButtonElement | undefined

  onMount(() => {
    const prev = document.activeElement instanceof HTMLElement ? document.activeElement : null
    queueMicrotask(() => closeBtnRef?.focus())
    onCleanup(() => {
      if (prev?.isConnected) prev.focus()
    })
  })

  const key = () => machineRowKey(props.row)
  const machineLimits = createMemo(() =>
    props.limits.filter((item) => item.machines.includes(key()) || item.machine_labels.includes(props.row.label)),
  )
  const metrics = () => props.row.metrics ?? null
  const stateLine = () =>
    hostStateText(props.row.state, {
      message: props.row.message,
      lastOkMs: props.row.last_ok_ms,
      sampledAtMs: props.row.sampled_at_ms ?? metrics()?.sampled_at_ms ?? null,
      nowMs: props.nowMs,
    })
  const costs = () => splitCostAmounts(props.measuredRow?.totals.cost)

  return (
    <div
      class="anim-fade fixed inset-0 z-40 flex justify-end bg-black/50"
      onClick={props.onClose}
    >
      <div
        ref={(el) => { panelRef = el }}
        data-insights-drilldown=""
        role="dialog"
        aria-modal="true"
        aria-label={`${props.row.label} machine details`}
        tabIndex={-1}
        class="insights-ui anim-pop flex h-full w-full max-w-[460px] flex-col border-l border-[var(--border-muted)] bg-[var(--panel)] pt-[var(--safe-top)] pb-[var(--safe-bottom)] shadow-[-12px_0_40px_rgba(0,0,0,0.45)]"
        onClick={(e) => e.stopPropagation()}
        onKeyDown={(e) => {
          if (e.key === 'Tab' && panelRef) {
            const focusable = [...panelRef.querySelectorAll<HTMLElement>(
              'button:not(:disabled), a[href], select:not(:disabled), input:not(:disabled), [tabindex]:not([tabindex="-1"])',
            )].filter((el) => el.getClientRects().length > 0)
            if (focusable.length > 0) {
              const first = focusable[0]!
              const last = focusable[focusable.length - 1]!
              if (e.shiftKey && document.activeElement === first) {
                e.preventDefault()
                last.focus()
              } else if (!e.shiftKey && document.activeElement === last) {
                e.preventDefault()
                first.focus()
              }
            }
          }
        }}
      >
        <div class="flex shrink-0 items-center gap-2 border-b border-[var(--border-muted)] px-4 py-3">
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-2">
              <h2 class="insights-text truncate text-[16px] font-semibold text-[var(--text)]">{props.row.label}</h2>
              <Show when={props.row.local}>
                <span class="insights-pill">this machine</span>
              </Show>
            </div>
            <Show when={stateLine()}>
              <p class="insights-text mt-0.5 text-[12px] text-[var(--text-muted)]">{stateLine()}</p>
            </Show>
          </div>
          <button
            ref={(el) => { closeBtnRef = el }}
            type="button"
            class="grid h-8 w-8 shrink-0 place-items-center rounded-[7px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] cursor-pointer"
            aria-label="Close machine details"
            onClick={props.onClose}
          >
            <Icon name="close" class="h-4 w-4" />
          </button>
        </div>

        <div class="min-h-0 flex-1 space-y-5 overflow-y-auto px-4 py-4 scrollbar-thin">
          {/* System info */}
          <section>
            <h3 class="insights-section-heading">System</h3>
            <dl class="mt-2 grid grid-cols-2 gap-x-4 gap-y-2 text-[12.5px]">
              <div>
                <dt class="text-[11px] text-[var(--text-subtle)]">OS / Arch</dt>
                <dd class="insights-text mono mt-0.5 text-[var(--text)]">
                  {metrics() ? `${metrics()!.os || '—'} · ${metrics()!.arch || '—'}` : '—'}
                </dd>
              </div>
              <div>
                <dt class="text-[11px] text-[var(--text-subtle)]">Verde version</dt>
                <dd class="insights-text mono mt-0.5 text-[var(--text)]">
                  {metrics()?.server_version || '—'}
                </dd>
              </div>
              <div>
                <dt class="text-[11px] text-[var(--text-subtle)]">Last sampled</dt>
                <dd class="insights-text mt-0.5 text-[var(--text-muted)]">
                  {props.row.sampled_at_ms
                    ? `${formatClockTime(props.row.sampled_at_ms)} (${formatRelativeAge(props.row.sampled_at_ms, props.nowMs)})`
                    : 'Never'}
                </dd>
              </div>
              <div>
                <dt class="text-[11px] text-[var(--text-subtle)]">State</dt>
                <dd class="insights-text mt-0.5 text-[var(--text-muted)]">
                  {props.row.state === 'ok' ? (props.row.stale ? 'Online (stale)' : 'Online') : stateLine()}
                </dd>
              </div>
            </dl>
          </section>

          {/* Agents */}
          <section>
            <h3 class="insights-section-heading">Agents</h3>
            <Show
              when={metrics()?.agents}
              fallback={<p class="insights-text mt-2 text-[12.5px] text-[var(--text-subtle)]">Unavailable</p>}
            >
              {(agents) => (
                <>
                  <div class="mt-2 grid grid-cols-3 gap-2">
                    <div class="insights-stat-box">
                      <div class="text-[11px] text-[var(--text-subtle)]">Working</div>
                      <div class="mono insights-text mt-0.5 text-[16px] font-semibold text-[var(--text)]">
                        {agents().working}
                      </div>
                    </div>
                    <div class="insights-stat-box">
                      <div class="text-[11px] text-[var(--text-subtle)]">Waiting</div>
                      <div class="mono insights-text mt-0.5 text-[16px] font-semibold text-[var(--text)]">
                        {agents().waiting}
                      </div>
                    </div>
                    <div class="insights-stat-box">
                      <div class="text-[11px] text-[var(--text-subtle)]">Queued</div>
                      <div class="mono insights-text mt-0.5 text-[16px] font-semibold text-[var(--text)]">
                        {agents().queued}
                      </div>
                    </div>
                  </div>
                  <Show when={agents().terminal_known === false}>
                    <p class="insights-text mt-2 text-[11.5px] text-[var(--text-subtle)]">
                      Counts are at least these values; foreground terminal agent liveness is unverified on this OS.
                    </p>
                  </Show>
                </>
              )}
            </Show>
          </section>

          {/* All Disks */}
          <section>
            <h3 class="insights-section-heading">Disks</h3>
            <Show
              when={(metrics()?.disks?.length ?? 0) > 0}
              fallback={<p class="insights-text mt-2 text-[12.5px] text-[var(--text-subtle)]">No disk metrics reported.</p>}
            >
              <div class="mt-2 space-y-3">
                <Index each={metrics()!.disks ?? []}>
                  {(disk) => {
                    const freePct = () => (disk().total_bytes > 0 ? (disk().available_bytes / disk().total_bytes) * 100 : 0)
                    const usedPct = () => 100 - freePct()
                    return (
                      <ResourceMeter
                        label={disk().label || disk().id}
                        valueText={`${formatBytes(disk().available_bytes)} free / ${formatBytes(disk().total_bytes)}`}
                        detailText={`${Math.round(freePct())}% free`}
                        percent={usedPct()}
                        ariaText={`${disk().label || disk().id}: ${formatBytes(disk().available_bytes)} free of ${formatBytes(disk().total_bytes)}`}
                        tone={meterTone('disk', freePct())}
                      />
                    )
                  }}
                </Index>
              </div>
            </Show>
          </section>

          {/* Machine Measured Usage */}
          <section>
            <h3 class="insights-section-heading">Measured usage (current range)</h3>
            <Show
              when={props.measuredRow && props.measuredRow.totals.turns > 0 ? props.measuredRow : null}
              fallback={<p class="insights-text mt-2 text-[12.5px] text-[var(--text-subtle)]">No turns recorded on this machine in the selected range.</p>}
            >
              {(row) => (
                <div class="mt-2 space-y-2 rounded-[8px] border border-[var(--border-muted)] bg-[var(--chat-black)] p-3 text-[12.5px]">
                  <div class="flex items-baseline justify-between">
                    <span class="text-[var(--text-subtle)]">Total tokens</span>
                    <span class="mono insights-text font-medium text-[var(--text)]">
                      {formatTokens(totalTokensOf(row().totals))}
                    </span>
                  </div>
                  <div class="flex items-baseline justify-between">
                    <span class="text-[var(--text-subtle)]">Turns measured</span>
                    <span class="mono insights-text text-[var(--text-muted)]">
                      {row().totals.turns_measured} / {row().totals.turns}
                    </span>
                  </div>
                  <Show when={costs().estimated.length > 0}>
                    <div class="flex items-baseline justify-between">
                      <span class="text-[var(--text-subtle)]">Estimated cost</span>
                      <span class="mono insights-text text-[var(--text)]">
                        {costs().estimated.map((c) => formatCostMicros(c.micros, c.currency)).join(' · ')}
                      </span>
                    </div>
                  </Show>
                  <Show when={costs().reported.length > 0}>
                    <div class="flex items-baseline justify-between">
                      <span class="text-[var(--text-subtle)]">Reported cost</span>
                      <span class="mono insights-text text-[var(--text)]">
                        {costs().reported.map((c) => formatCostMicros(c.micros, c.currency)).join(' · ')}
                      </span>
                    </div>
                  </Show>
                </div>
              )}
            </Show>
          </section>

          {/* Machine Plan Limits */}
          <section>
            <h3 class="insights-section-heading">Plan limits on this machine</h3>
            <Show
              when={machineLimits().length > 0}
              fallback={<p class="insights-text mt-2 text-[12.5px] text-[var(--text-subtle)]">No plan limits reported for this machine.</p>}
            >
              <div class="mt-2 space-y-2.5">
                <Index each={machineLimits()}>
                  {(account) => <AccountLimitCard account={account()} nowMs={props.nowMs} compact />}
                </Index>
              </div>
            </Show>
          </section>
        </div>

        <div class="flex shrink-0 items-center gap-2 border-t border-[var(--border-muted)] px-4 py-3">
          <button
            type="button"
            class="min-h-[36px] flex-1 rounded-[7px] border border-[var(--border-muted)] px-3 text-[12.5px] text-[var(--text)] hover:bg-[var(--accent-hover)] cursor-pointer"
            onClick={props.onOpenChats}
          >
            Open chats
          </button>
          <Show when={props.isOwner}>
            <button
              type="button"
              class="min-h-[36px] flex-1 rounded-[7px] border border-[var(--border-muted)] px-3 text-[12.5px] text-[var(--text-muted)] hover:bg-[var(--accent-hover)] hover:text-[var(--text)] cursor-pointer"
              onClick={props.onManagePairing}
            >
              Manage pairing
            </button>
          </Show>
        </div>
      </div>
    </div>
  )
}

// ---- Limit Window Bar -------------------------------------------------------

export function LimitWindowBar(props: {
  window: UsageWindow
  nowMs: number
  providerLabel: string
}) {
  const pres = createMemo(() => computeWindowPresentation(props.window, props.nowMs))

  const barToneClass = () => {
    if (pres().resetDue) return 'insights-meter-neutral opacity-45'
    if (pres().severity === 'critical') return 'insights-meter-critical'
    if (pres().severity === 'warning') return 'insights-meter-warn'
    return 'insights-meter-accent'
  }

  const headlinePct = () => {
    if (pres().resetDue) return 'Reset due'
    if (pres().leftPercent === null) return '—'
    return `${Math.round(pres().leftPercent!)}% left`
  }

  const ariaValueText = () => {
    if (pres().resetDue) return `${props.providerLabel} ${props.window.label}: reset due, refresh to read new window`
    if (pres().leftPercent === null || pres().usedPercent === null) {
      return `${props.providerLabel} ${props.window.label}: usage unknown`
    }
    const resetPart = props.window.resets_at_ms
      ? `, resets ${formatResetTime(props.window.resets_at_ms, props.nowMs)}`
      : ''
    const pacePart = pres().paceText ? `, ${pres().paceText}` : ''
    return `${props.providerLabel} ${props.window.label}: ${Math.round(pres().leftPercent!)}% left (${Math.round(pres().usedPercent!)}% used)${resetPart}${pacePart}`
  }

  return (
    <div class="space-y-1">
      <div class="flex flex-wrap items-baseline justify-between gap-2 text-[12.5px]">
        <span class="insights-text font-medium text-[var(--text)]">{props.window.label}</span>
        <div class="flex items-baseline gap-2">
          <span
            class={`mono insights-text font-semibold ${
              pres().resetDue
                ? 'text-[var(--text-subtle)]'
                : pres().severity === 'critical'
                  ? 'text-[var(--danger)]'
                  : pres().severity === 'warning'
                    ? 'text-[var(--warning)]'
                    : 'text-[var(--text)]'
            }`}
          >
            {headlinePct()}
          </span>
          <Show when={!pres().resetDue && pres().usedPercent !== null}>
            <span class="mono insights-text text-[11px] text-[var(--text-subtle)]">
              ({Math.round(pres().usedPercent!)}% used)
            </span>
          </Show>
        </div>
      </div>

      <div
        role="meter"
        aria-label={`${props.providerLabel} ${props.window.label}`}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={!pres().resetDue && pres().leftPercent !== null ? Math.round(pres().leftPercent!) : undefined}
        aria-valuetext={ariaValueText()}
        class="insights-window-track"
      >
        <div
          class={`insights-meter-fill ${barToneClass()}`}
          style={{
            width: !pres().resetDue && pres().leftPercent !== null ? `${pres().leftPercent}%` : '0%',
          }}
        />
        <Show when={!pres().resetDue && pres().evenLeftPercent !== null}>
          <span
            class="insights-pace-tick"
            style={{ left: `${pres().evenLeftPercent}%` }}
            title={`Even pace leaves ${Math.round(pres().evenLeftPercent!)}% now`}
            aria-hidden="true"
          />
        </Show>
      </div>

      <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-0.5 text-[11.5px] text-[var(--text-subtle)]">
        <span class="insights-text">
          {pres().paceText ?? ' '}
        </span>
        <Show when={props.window.resets_at_ms}>
          {(resetMs) => (
            <span class="mono insights-text shrink-0 text-[var(--time)]">
              {pres().resetDue
                ? `reset passed ${formatResetTime(resetMs(), props.nowMs)}`
                : `resets ${formatResetTime(resetMs(), props.nowMs)} (${formatCountdown(resetMs(), props.nowMs)})`}
            </span>
          )}
        </Show>
      </div>
    </div>
  )
}

// ---- Account Credits ("Account spend") --------------------------------------

function AccountSpendBlock(props: { credits: UsageCredits }) {
  const summary = () => {
    const c = props.credits
    if (c.unlimited) return 'Unlimited'
    if (c.enabled === false) return 'Off'
    if (typeof c.used === 'number' && typeof c.limit === 'number') {
      return `${formatMajorCurrency(c.used, c.currency)} / ${formatMajorCurrency(c.limit, c.currency)}`
    }
    if (typeof c.balance === 'number') {
      return `${formatMajorCurrency(c.balance, c.currency)} balance`
    }
    if (typeof c.used === 'number') {
      return `${formatMajorCurrency(c.used, c.currency)} used`
    }
    return c.enabled ? 'Enabled' : '—'
  }
  return (
    <div class="mt-3 border-t border-[var(--border-muted)] pt-2.5">
      <div class="text-[10.5px] font-semibold tracking-wider text-[var(--text-subtle)] uppercase">Account spend</div>
      <div class="mt-1 flex flex-wrap items-baseline justify-between gap-2 text-[12px]">
        <span class="insights-text text-[var(--text-muted)]">{props.credits.label}</span>
        <span class="mono insights-text font-medium text-[var(--text)]">{summary()}</span>
      </div>
      <Show when={props.credits.note}>
        <p class="insights-text mt-1 text-[11.5px] text-[var(--text-subtle)]">{props.credits.note}</p>
      </Show>
    </div>
  )
}

// ---- Account Limit Card -----------------------------------------------------

function providerStatusLabel(status: string): string {
  switch (status) {
    case 'not_signed_in':
      return 'Not signed in'
    case 'not_supported':
      return 'Not supported'
    case 'unavailable':
      return 'No plan limits'
    case 'error':
      return 'Unavailable'
    default:
      return status
  }
}

export function AccountLimitCard(props: {
  account: MergedAccountLimit
  nowMs: number
  compact?: boolean
}) {
  const machinesText = () => (props.account.machine_labels ?? []).join(', ')

  return (
    <article class={`insights-card ${props.compact ? 'p-3' : 'p-4'}`}>
      <div class="flex flex-wrap items-start justify-between gap-2">
        <div class="flex min-w-0 items-center gap-2">
          <ProviderGlyph provider={props.account.provider} class="h-4 w-4 shrink-0" />
          <div class="min-w-0">
            <div class="flex flex-wrap items-center gap-1.5">
              <h4 class="insights-text truncate text-[14px] font-semibold text-[var(--text)]">
                {props.account.label || displayProviderName(props.account.provider)}
              </h4>
              <Show when={props.account.plan}>
                <span class="insights-pill">{props.account.plan}</span>
              </Show>
              <Show when={props.account.stale}>
                <span class="insights-pill insights-pill-warn">stale</span>
              </Show>
            </div>
            <Show when={machinesText()}>
              <p class="insights-text mt-0.5 truncate text-[11.5px] text-[var(--text-subtle)]">
                {machinesText()}
              </p>
            </Show>
          </div>
        </div>

        <Show when={props.account.status !== 'ok'}>
          <span class="insights-pill">{providerStatusLabel(props.account.status)}</span>
        </Show>
        <Show when={props.account.status === 'ok' && props.account.fetched_at_ms > 0}>
          <span class="insights-text shrink-0 text-[11px] text-[var(--text-subtle)]">
            {formatRelativeAge(props.account.fetched_at_ms, props.nowMs)}
          </span>
        </Show>
      </div>

      <Show when={props.account.shared_uncertain}>
        <p class="insights-text mt-2 rounded-[6px] border border-[var(--border-muted)] bg-[var(--chat-black)] px-2.5 py-1.5 text-[11.5px] text-[var(--text-muted)]">
          May be the same account as another machine
        </p>
      </Show>

      <Show when={props.account.status === 'ok'}>
        <Show
          when={props.account.windows.length > 0}
          fallback={
            <p class="insights-text mt-3 text-[12px] text-[var(--text-subtle)]">
              {props.account.message || 'No active limit windows reported.'}
            </p>
          }
        >
          <div class="mt-3 space-y-3">
            <Index each={props.account.windows}>
              {(win) => (
                <LimitWindowBar
                  window={win()}
                  nowMs={props.nowMs}
                  providerLabel={props.account.label || displayProviderName(props.account.provider)}
                />
              )}
            </Index>
          </div>
        </Show>
        <Show when={props.account.message && props.account.windows.length > 0}>
          <p class="insights-text mt-2 text-[11.5px] text-[var(--text-subtle)]">{props.account.message}</p>
        </Show>
      </Show>

      <Show when={props.account.status !== 'ok'}>
        <p class="insights-text mt-2.5 text-[12px] text-[var(--text-muted)]">
          {props.account.message || providerStatusLabel(props.account.status)}
        </p>
      </Show>

      <Show when={props.account.credits}>
        {(credits) => <AccountSpendBlock credits={credits()} />}
      </Show>
    </article>
  )
}

// ---- Resets Agenda + Wide Timeline Axis -------------------------------------

export function ResetsAgenda(props: {
  limits: readonly MergedAccountLimit[]
  nowMs: number
}) {
  const agenda = createMemo(() => groupResetsAgenda(props.limits, props.nowMs))
  const [focusedId, setFocusedId] = createSignal<string | null>(null)
  let containerRef: HTMLElement | undefined

  const focusRow = (id: string) => {
    setFocusedId(id)
    queueMicrotask(() => {
      const target = containerRef?.querySelector<HTMLElement>(`[data-reset-row="${CSS.escape(id)}"]`)
      if (target) {
        target.scrollIntoView({ block: 'nearest' })
        target.focus()
      }
    })
  }

  // Timeline span across upcoming resets (bounded cleanly when 1 or many items).
  const timelineMarks = createMemo(() => {
    const list = agenda().items
    if (list.length === 0) return []
    const minMs = Math.min(props.nowMs, list[0]!.resetsAtMs)
    const maxMs = Math.max(list[list.length - 1]!.resetsAtMs, minMs + 3_600_000)
    const span = Math.max(1, maxMs - minMs)
    return list.map((item) => ({
      item,
      posPct: Math.max(2, Math.min(98, ((item.resetsAtMs - minMs) / span) * 100)),
    }))
  })

  const onAxisKeyDown = (event: KeyboardEvent, index: number) => {
    const marks = timelineMarks()
    if (marks.length === 0) return
    const nextIdx =
      event.key === 'ArrowRight'
        ? (index + 1) % marks.length
        : event.key === 'ArrowLeft'
          ? (index - 1 + marks.length) % marks.length
          : event.key === 'Home'
            ? 0
            : event.key === 'End'
              ? marks.length - 1
              : -1
    if (nextIdx < 0) return
    event.preventDefault()
    const nextItem = marks[nextIdx]!.item
    containerRef?.querySelector<HTMLElement>(`[data-reset-mark="${CSS.escape(nextItem.id)}"]`)?.focus()
  }

  return (
    <Show when={agenda().items.length > 0}>
      <section ref={(el) => { containerRef = el }} class="insights-card p-3.5" aria-label="Upcoming resets">
        <div class="flex items-center justify-between gap-2">
          <h3 class="insights-section-heading">Resets</h3>
          <span class="insights-text text-[11px] text-[var(--text-subtle)]">
            {agenda().items.length} {agenda().items.length === 1 ? 'window' : 'windows'}
          </span>
        </div>

        {/* Slim horizontal reset timeline on wide screens */}
        <div class="mt-3 hidden lg:block">
          <div class="relative h-6" role="group" aria-label="Reset timeline">
            <div class="absolute inset-x-0 top-1/2 h-[2px] -translate-y-1/2 rounded-full bg-[var(--panel-muted)]" />
            <Index each={timelineMarks()}>
              {(mark, idx) => (
                <button
                  type="button"
                  data-reset-mark={mark().item.id}
                  class={`insights-timeline-mark ${
                    focusedId() === mark().item.id ? 'insights-timeline-mark-active' : ''
                  } ${
                    mark().item.severity === 'critical'
                      ? 'bg-[var(--danger)]'
                      : mark().item.severity === 'warning'
                        ? 'bg-[var(--warning)]'
                        : 'bg-[var(--accent)]'
                  }`}
                  style={{ left: `${mark().posPct}%` }}
                  title={`${formatResetTime(mark().item.resetsAtMs, props.nowMs)} · ${mark().item.providerLabel} ${mark().item.windowLabel}`}
                  aria-label={`Jump to ${mark().item.providerLabel} ${mark().item.windowLabel}, resets ${formatResetTime(mark().item.resetsAtMs, props.nowMs)}`}
                  onClick={() => focusRow(mark().item.id)}
                  onKeyDown={(e) => onAxisKeyDown(e, idx)}
                />
              )}
            </Index>
          </div>
          <div class="flex justify-between text-[10.5px] text-[var(--text-subtle)]">
            <span>Now</span>
            <span>{formatResetTime(agenda().items[agenda().items.length - 1]!.resetsAtMs, props.nowMs)}</span>
          </div>
        </div>

        {/* Grouped agenda list */}
        <div class="mt-3 space-y-3">
          <Index each={agenda().groups}>
            {(group) => (
              <div>
                <div class="mb-1 text-[11px] font-semibold text-[var(--text-subtle)]">{group().bucket}</div>
                <ul class="space-y-1">
                  <Index each={group().items}>
                    {(item: () => ResetAgendaItem) => (
                      <li
                        data-reset-row={item().id}
                        tabIndex={-1}
                        class={`flex flex-wrap items-baseline gap-x-2 gap-y-0.5 rounded-[6px] px-2 py-1 text-[12.5px] outline-none ${
                          focusedId() === item().id ? 'bg-[var(--accent-wash)]' : ''
                        }`}
                      >
                        <span class="mono insights-text shrink-0 text-[var(--time)]">
                          {formatClockTime(item().resetsAtMs)}
                        </span>
                        <span class="text-[var(--text-subtle)]" aria-hidden="true">·</span>
                        <span class="insights-text font-medium text-[var(--text)]">
                          {item().providerLabel} {item().windowLabel}
                        </span>
                        <span class="text-[var(--text-subtle)]" aria-hidden="true">·</span>
                        <span
                          class={`mono insights-text ${
                            item().resetDue
                              ? 'text-[var(--text-subtle)]'
                              : item().severity === 'critical'
                                ? 'text-[var(--danger)]'
                                : item().severity === 'warning'
                                  ? 'text-[var(--warning)]'
                                  : 'text-[var(--text-muted)]'
                          }`}
                        >
                          {item().resetDue
                            ? 'Reset due · refresh'
                            : item().leftPercent !== null
                              ? `${Math.round(item().leftPercent!)}% left`
                              : '—'}
                        </span>
                        <span class="mono insights-text ml-auto text-[11px] text-[var(--text-subtle)]">
                          {item().resetDue ? '' : formatCountdown(item().resetsAtMs, props.nowMs)}
                        </span>
                      </li>
                    )}
                  </Index>
                </ul>
              </div>
            )}
          </Index>
        </div>
      </section>
    </Show>
  )
}

// ---- Stacked Provider Bar Chart ---------------------------------------------

interface ChartBucket {
  startMs: number
  label: string
  segments: Array<{ provider: string; value: number; color: string }>
  total: number
}

function buildChartBuckets(
  series: readonly UsageSeriesPoint[],
  range: UsageRange,
  metric: 'tokens' | 'cost_estimated' | 'cost_reported',
  providersOrder: readonly string[],
): ChartBucket[] {
  const byTime = new Map<number, Map<string, number>>()
  for (const pt of series) {
    const val =
      metric === 'tokens'
        ? pt.tokens || 0
        : metric === 'cost_estimated'
          ? pt.cost_estimated_micros || 0
          : pt.cost_reported_micros || 0
    if (val <= 0) continue
    let bucket = byTime.get(pt.start_ms)
    if (!bucket) {
      bucket = new Map<string, number>()
      byTime.set(pt.start_ms, bucket)
    }
    bucket.set(pt.provider, (bucket.get(pt.provider) ?? 0) + val)
  }

  const timestamps = [...byTime.keys()].sort((a, b) => a - b)
  return timestamps.map((startMs) => {
    const map = byTime.get(startMs)!
    const segments = providersOrder
      .map((provider, idx) => ({
        provider,
        value: map.get(provider) ?? 0,
        color: providerChartColor(provider, idx),
      }))
      .filter((seg) => seg.value > 0)
    const total = segments.reduce((sum, seg) => sum + seg.value, 0)
    return { startMs, label: formatBucketLabel(startMs, range), segments, total }
  })
}

export function UsageStackedChart(props: {
  series: readonly UsageSeriesPoint[]
  range: UsageRange
  mode: 'tokens' | 'cost'
  currency?: string
}) {
  const providersOrder = createMemo(() => {
    const set = new Set<string>()
    for (const pt of props.series) {
      if (pt.provider) set.add(pt.provider)
    }
    return [...set].sort()
  })

  const hasEstimated = createMemo(() => props.series.some((pt) => (pt.cost_estimated_micros || 0) > 0))
  const hasReported = createMemo(() => props.series.some((pt) => (pt.cost_reported_micros || 0) > 0))

  // Never sum estimated + reported into one combined cost bar.
  const [costSeriesKind, setCostSeriesKind] = createSignal<'estimated' | 'reported'>('estimated')
  createEffect(() => {
    if (props.mode !== 'cost') return
    if (costSeriesKind() === 'estimated' && !hasEstimated() && hasReported()) {
      setCostSeriesKind('reported')
    } else if (costSeriesKind() === 'reported' && !hasReported() && hasEstimated()) {
      setCostSeriesKind('estimated')
    }
  })

  const activeMetric = () =>
    props.mode === 'tokens'
      ? 'tokens'
      : costSeriesKind() === 'reported'
        ? 'cost_reported'
        : 'cost_estimated'

  const buckets = createMemo(() =>
    buildChartBuckets(props.series, props.range, activeMetric(), providersOrder()),
  )
  const maxVal = createMemo(() => Math.max(1, ...buckets().map((b) => b.total)))

  const formatValue = (v: number) =>
    props.mode === 'tokens' ? formatTokens(v) : formatCostMicros(v, props.currency ?? 'USD')

  return (
    <Show
      when={buckets().length > 0}
      fallback={
        <div class="insights-card p-4 text-[12.5px] text-[var(--text-subtle)] insights-text">
          {props.mode === 'cost'
            ? 'No cost timeline data for this selection.'
            : 'No activity buckets in this range yet.'}
        </div>
      }
    >
      <section class="insights-card p-4" aria-label={props.mode === 'tokens' ? 'Tokens over time' : 'Cost over time'}>
        <div class="flex flex-wrap items-center justify-between gap-2">
          <div class="flex items-center gap-2">
            <h3 class="insights-section-heading">
              {props.mode === 'tokens'
                ? 'Tokens over time'
                : costSeriesKind() === 'reported'
                  ? 'Reported cost over time'
                  : 'Estimated cost over time'}
            </h3>
            <Show when={props.mode === 'cost' && hasEstimated() && hasReported()}>
              <div class="flex overflow-hidden rounded-[6px] border border-[var(--border-muted)] text-[11px]" role="radiogroup" aria-label="Cost series basis">
                <button
                  type="button"
                  role="radio"
                  aria-checked={costSeriesKind() === 'estimated'}
                  class={`px-2 py-0.5 cursor-pointer ${
                    costSeriesKind() === 'estimated'
                      ? 'bg-[var(--accent-dim)] text-[var(--accent)]'
                      : 'text-[var(--text-muted)] hover:bg-[var(--accent-hover)]'
                  }`}
                  onClick={() => setCostSeriesKind('estimated')}
                >
                  Estimated
                </button>
                <button
                  type="button"
                  role="radio"
                  aria-checked={costSeriesKind() === 'reported'}
                  class={`px-2 py-0.5 cursor-pointer ${
                    costSeriesKind() === 'reported'
                      ? 'bg-[var(--accent-dim)] text-[var(--accent)]'
                      : 'text-[var(--text-muted)] hover:bg-[var(--accent-hover)]'
                  }`}
                  onClick={() => setCostSeriesKind('reported')}
                >
                  Reported
                </button>
              </div>
            </Show>
          </div>
          <div class="flex flex-wrap items-center gap-3 text-[11px] text-[var(--text-muted)]">
            <For each={providersOrder()}>
              {(prov, idx) => (
                <span class="flex items-center gap-1.5">
                  <span
                    class="inline-block h-2 w-2 rounded-[2px]"
                    style={{ background: providerChartColor(prov, idx()) }}
                    aria-hidden="true"
                  />
                  <span class="insights-text">{displayProviderName(prov)}</span>
                </span>
              )}
            </For>
          </div>
        </div>

        <div class="mt-3 flex h-32 items-end gap-1 overflow-x-auto pb-1 scrollbar-thin" role="img" aria-label={`${props.mode === 'tokens' ? 'Stacked token' : 'Stacked cost'} bar chart across ${buckets().length} buckets`}>
          <For each={buckets()}>
            {(bucket) => {
              const heightPct = Math.max(4, Math.round((bucket.total / maxVal()) * 100))
              const breakdown = bucket.segments
                .map((seg) => `${displayProviderName(seg.provider)}: ${formatValue(seg.value)}`)
                .join(', ')
              return (
                <div
                  class="group flex h-full min-w-[14px] flex-1 flex-col items-center justify-end gap-1"
                  title={`${bucket.label} — ${formatValue(bucket.total)} (${breakdown})`}
                >
                  <div
                    class="flex w-full max-w-[28px] flex-col-reverse overflow-hidden rounded-t-[3px] bg-[var(--panel-muted)]"
                    style={{ height: `${heightPct}%` }}
                  >
                    <For each={bucket.segments}>
                      {(seg) => (
                        <div
                          style={{
                            height: `${Math.max(2, (seg.value / bucket.total) * 100)}%`,
                            background: seg.color,
                          }}
                        />
                      )}
                    </For>
                  </div>
                </div>
              )
            }}
          </For>
        </div>
        <div class="mt-1 flex justify-between text-[10.5px] text-[var(--text-subtle)] mono">
          <span class="insights-text">{buckets()[0]?.label ?? ''}</span>
          <span class="insights-text">Peak {formatValue(maxVal())}</span>
          <span class="insights-text">{buckets()[buckets().length - 1]?.label ?? ''}</span>
        </div>
      </section>
    </Show>
  )
}

// ---- Provider -> Model -> Machine Breakdown Table ---------------------------

function formatCostCell(costs: readonly CostAmount[], emptyText: string): string {
  if (costs.length === 0) return emptyText
  return costs.map((c) => formatCostMicros(c.micros, c.currency)).join(' · ')
}

export function UsageBreakdownTable(props: {
  mode: 'tokens' | 'cost'
  byProvider: readonly ProviderUsageRow[]
  byModel: readonly ModelUsageRow[]
  byMachine: readonly MachineUsageRow[]
  selectedProvider: string
  selectedModel: string
  onSelectModel: (provider: string, model: string) => void
  onSelectMachine: (runtimeId: string) => void
}) {
  const [expandedProviders, setExpandedProviders] = createSignal<Record<string, boolean>>({})

  const isExpanded = (provider: string) =>
    props.selectedProvider === provider || expandedProviders()[provider] === true

  const toggleProvider = (provider: string) => {
    setExpandedProviders((prev) => ({ ...prev, [provider]: !prev[provider] }))
  }

  const modelsForProvider = (provider: string) =>
    props.byModel.filter((m) => m.provider.toLowerCase() === provider.toLowerCase())

  return (
    <div class="space-y-4">
      {/* Provider -> Model drilldown table */}
      <section class="insights-card overflow-hidden">
        <div class="border-b border-[var(--border-muted)] px-4 py-2.5">
          <h3 class="insights-section-heading">By provider &amp; model</h3>
        </div>
        <Show
          when={props.byProvider.length > 0}
          fallback={
            <p class="insights-text px-4 py-4 text-[12.5px] text-[var(--text-subtle)]">
              No measured provider activity in this range.
            </p>
          }
        >
          <div class="overflow-x-auto">
            <table class="w-full border-collapse text-left text-[12.5px]">
              <thead>
                <tr class="border-b border-[var(--border-muted)] text-[11px] text-[var(--text-subtle)]">
                  <th class="px-4 py-2 font-medium">Provider / Model</th>
                  <Show
                    when={props.mode === 'tokens'}
                    fallback={
                      <>
                        <th class="px-3 py-2 text-right font-medium">Estimated</th>
                        <th class="px-3 py-2 text-right font-medium">Reported</th>
                        <th class="px-4 py-2 text-right font-medium">Cost turns</th>
                      </>
                    }
                  >
                    <th class="px-3 py-2 text-right font-medium">Total</th>
                    <th class="hidden px-3 py-2 text-right font-medium sm:table-cell">Input</th>
                    <th class="hidden px-3 py-2 text-right font-medium sm:table-cell">Output</th>
                    <th class="hidden px-3 py-2 text-right font-medium md:table-cell">Cache R/W</th>
                    <th class="px-4 py-2 text-right font-medium">Turns</th>
                  </Show>
                </tr>
              </thead>
              <tbody>
                <Index each={props.byProvider}>
                  {(provRow) => {
                    const models = () => modelsForProvider(provRow().provider)
                    const costs = () => splitCostAmounts(provRow().totals.cost)
                    const noCost = () => provRow().totals.turns_with_cost === 0
                    return (
                      <>
                        <tr class="border-b border-[var(--border-muted)] bg-[var(--panel)] hover:bg-[var(--accent-hover)]">
                          <td class="px-4 py-2">
                            <button
                              type="button"
                              class="flex items-center gap-2 text-left font-medium text-[var(--text)] cursor-pointer"
                              aria-expanded={isExpanded(provRow().provider)}
                              onClick={() => toggleProvider(provRow().provider)}
                            >
                              <Icon
                                name={isExpanded(provRow().provider) ? 'chevronDown' : 'chevron'}
                                class="h-3.5 w-3.5 shrink-0 text-[var(--text-subtle)]"
                              />
                              <ProviderGlyph provider={provRow().provider} class="h-4 w-4 shrink-0" />
                              <span class="insights-text">{displayProviderName(provRow().provider)}</span>
                              <span class="text-[11px] font-normal text-[var(--text-subtle)]">
                                ({models().length})
                              </span>
                            </button>
                          </td>
                          <Show
                            when={props.mode === 'tokens'}
                            fallback={
                              <>
                                <td class="mono insights-text px-3 py-2 text-right text-[var(--text)]">
                                  {noCost() ? 'No cost reported' : formatCostCell(costs().estimated, '—')}
                                </td>
                                <td class="mono insights-text px-3 py-2 text-right text-[var(--text)]">
                                  {noCost() ? '—' : formatCostCell(costs().reported, '—')}
                                </td>
                                <td class="mono insights-text px-4 py-2 text-right text-[var(--text-muted)]">
                                  {provRow().totals.turns_with_cost} / {provRow().totals.turns}
                                </td>
                              </>
                            }
                          >
                            <td class="mono insights-text px-3 py-2 text-right font-medium text-[var(--text)]">
                              {formatTokens(totalTokensOf(provRow().totals))}
                            </td>
                            <td class="mono insights-text hidden px-3 py-2 text-right text-[var(--text-muted)] sm:table-cell">
                              {formatTokens(provRow().totals.input)}
                            </td>
                            <td class="mono insights-text hidden px-3 py-2 text-right text-[var(--text-muted)] sm:table-cell">
                              {formatTokens(provRow().totals.output)}
                            </td>
                            <td class="mono insights-text hidden px-3 py-2 text-right text-[var(--text-subtle)] md:table-cell">
                              {formatTokens(provRow().totals.cache_read)} / {formatTokens(provRow().totals.cache_write)}
                            </td>
                            <td class="mono insights-text px-4 py-2 text-right text-[var(--text-muted)]">
                              {provRow().totals.turns_measured} / {provRow().totals.turns}
                            </td>
                          </Show>
                        </tr>
                        <Show when={isExpanded(provRow().provider)}>
                          <Index each={models()}>
                            {(modelRow) => {
                              const mCosts = () => splitCostAmounts(modelRow().totals.cost)
                              const mNoCost = () => modelRow().totals.turns_with_cost === 0
                              const activeModel = () =>
                                props.selectedModel.toLowerCase() === modelRow().model.toLowerCase() &&
                                props.selectedProvider.toLowerCase() === modelRow().provider.toLowerCase()
                              return (
                                <tr
                                  class={`border-b border-[var(--border-muted)] bg-[var(--chat-black)] hover:bg-[var(--accent-hover)] ${
                                    activeModel() ? 'bg-[var(--accent-wash)]' : ''
                                  }`}
                                >
                                  <td class="py-1.5 pr-4 pl-10">
                                    <button
                                      type="button"
                                      class="mono insights-text text-left text-[12px] text-[var(--text-muted)] hover:text-[var(--text)] cursor-pointer"
                                      onClick={() => props.onSelectModel(modelRow().provider, modelRow().model)}
                                      title={`Filter to ${modelRow().model}`}
                                    >
                                      {modelRow().model || '(unknown model)'}
                                    </button>
                                  </td>
                                  <Show
                                    when={props.mode === 'tokens'}
                                    fallback={
                                      <>
                                        <td class="mono insights-text px-3 py-1.5 text-right text-[var(--text-muted)]">
                                          {mNoCost() ? 'No cost reported' : formatCostCell(mCosts().estimated, '—')}
                                        </td>
                                        <td class="mono insights-text px-3 py-1.5 text-right text-[var(--text-muted)]">
                                          {mNoCost() ? '—' : formatCostCell(mCosts().reported, '—')}
                                        </td>
                                        <td class="mono insights-text px-4 py-1.5 text-right text-[var(--text-subtle)]">
                                          {modelRow().totals.turns_with_cost} / {modelRow().totals.turns}
                                        </td>
                                      </>
                                    }
                                  >
                                    <td class="mono insights-text px-3 py-1.5 text-right text-[var(--text-muted)]">
                                      {formatTokens(totalTokensOf(modelRow().totals))}
                                    </td>
                                    <td class="mono insights-text hidden px-3 py-1.5 text-right text-[var(--text-subtle)] sm:table-cell">
                                      {formatTokens(modelRow().totals.input)}
                                    </td>
                                    <td class="mono insights-text hidden px-3 py-1.5 text-right text-[var(--text-subtle)] sm:table-cell">
                                      {formatTokens(modelRow().totals.output)}
                                    </td>
                                    <td class="mono insights-text hidden px-3 py-1.5 text-right text-[var(--text-subtle)] md:table-cell">
                                      {formatTokens(modelRow().totals.cache_read)} / {formatTokens(modelRow().totals.cache_write)}
                                    </td>
                                    <td class="mono insights-text px-4 py-1.5 text-right text-[var(--text-subtle)]">
                                      {modelRow().totals.turns_measured} / {modelRow().totals.turns}
                                    </td>
                                  </Show>
                                </tr>
                              )
                            }}
                          </Index>
                        </Show>
                      </>
                    )
                  }}
                </Index>
              </tbody>
            </table>
          </div>
        </Show>
      </section>

      {/* By Machine table */}
      <Show when={props.byMachine.length > 0}>
        <section class="insights-card overflow-hidden">
          <div class="border-b border-[var(--border-muted)] px-4 py-2.5">
            <h3 class="insights-section-heading">By machine</h3>
          </div>
          <div class="overflow-x-auto">
            <table class="w-full border-collapse text-left text-[12.5px]">
              <thead>
                <tr class="border-b border-[var(--border-muted)] text-[11px] text-[var(--text-subtle)]">
                  <th class="px-4 py-2 font-medium">Machine</th>
                  <Show
                    when={props.mode === 'tokens'}
                    fallback={
                      <>
                        <th class="px-3 py-2 text-right font-medium">Estimated</th>
                        <th class="px-3 py-2 text-right font-medium">Reported</th>
                        <th class="px-4 py-2 text-right font-medium">Cost turns</th>
                      </>
                    }
                  >
                    <th class="px-3 py-2 text-right font-medium">Total</th>
                    <th class="px-4 py-2 text-right font-medium">Turns</th>
                  </Show>
                </tr>
              </thead>
              <tbody>
                <Index each={props.byMachine}>
                  {(row) => {
                    const costs = () => splitCostAmounts(row().totals.cost)
                    const noCost = () => row().totals.turns_with_cost === 0
                    return (
                      <tr class="border-b border-[var(--border-muted)] last:border-b-0 hover:bg-[var(--accent-hover)]">
                        <td class="px-4 py-2">
                          <button
                            type="button"
                            class="flex items-center gap-2 text-left text-[var(--text)] cursor-pointer"
                            onClick={() => props.onSelectMachine(row().runtime_id)}
                          >
                            <span class="insights-text font-medium">{row().label}</span>
                            <Show when={row().local}>
                              <span class="insights-pill">this machine</span>
                            </Show>
                          </button>
                        </td>
                        <Show
                          when={props.mode === 'tokens'}
                          fallback={
                            <>
                              <td class="mono insights-text px-3 py-2 text-right text-[var(--text)]">
                                {noCost() ? 'No cost reported' : formatCostCell(costs().estimated, '—')}
                              </td>
                              <td class="mono insights-text px-3 py-2 text-right text-[var(--text)]">
                                {noCost() ? '—' : formatCostCell(costs().reported, '—')}
                              </td>
                              <td class="mono insights-text px-4 py-2 text-right text-[var(--text-muted)]">
                                {row().totals.turns_with_cost} / {row().totals.turns}
                              </td>
                            </>
                          }
                        >
                          <td class="mono insights-text px-3 py-2 text-right font-medium text-[var(--text)]">
                            {formatTokens(totalTokensOf(row().totals))}
                          </td>
                          <td class="mono insights-text px-4 py-2 text-right text-[var(--text-muted)]">
                            {row().totals.turns_measured} / {row().totals.turns}
                          </td>
                        </Show>
                      </tr>
                    )
                  }}
                </Index>
              </tbody>
            </table>
          </div>
        </section>
      </Show>
    </div>
  )
}
