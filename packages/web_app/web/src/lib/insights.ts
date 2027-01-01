/// Data layer, capability detection, polling, and pure formatting/merge helpers
/// for the Machines & Usage surface.
///
/// Transport contract:
/// - Owner sessions with `fleet.overview.v1` call `machines.overview` and
///   `usage.overview` via `/api/rpc` with a two-step paint (`wait_ms: 0` first
///   for instant cached rows, then once with `wait_ms: 8000` when pending or
///   forced refresh).
/// - Paired browser sessions (and older owner daemons without
///   `fleet.overview.v1`) call per-host `host.metrics`, `usage.summary`, and
///   `providers.usage` directly via `/api/rpc`, never `/api/chat-connection-rpc`.
/// - Missing capabilities are detected from `core.capabilities` before calling,
///   rendering `"Update Verde on this machine"` for missing parts while keeping
///   supported parts (e.g. `providers.usage.v1`) functional.

import { batch, createSignal } from 'solid-js'

import { fetchRpc, runtimeCapabilities, unwrapResult } from './live'
import type { RpcEnvelope } from './types'

export const CAP_FLEET_OVERVIEW = 'fleet.overview.v1'
export const CAP_HOST_METRICS = 'host.metrics.v1'
export const CAP_USAGE_SUMMARY = 'usage.summary.v1'
export const CAP_PROVIDERS_USAGE = 'providers.usage.v1'

export const METRICS_POLL_MS = 10_000
export const LIMITS_POLL_MS = 5 * 60_000
export const COUNTDOWN_TICK_MS = 30_000
export const FLEET_WAIT_MS = 8_000
export const PROVIDERS_WAIT_MS = 6_000

export const INSIGHTS_FILTERS_STORAGE_KEY = 'verde:web:insights-filters:v1'
const MINUTES_PER_WEEK = 7 * 24 * 60

export type HostState =
  | 'ok'
  | 'connecting'
  | 'offline'
  | 'unresponsive'
  | 'access_revoked'
  | 'identity_changed'
  | 'no_permission'
  | 'needs_update'
  | 'needs_app'
  | (string & {})

export type UsageRange = '24h' | '7d' | '30d' | 'all'
export type UsageViewMode = 'limits' | 'tokens' | 'cost'
export type UsageParts = 'limits' | 'measured' | 'both'
export type InsightsSectionTab = 'machines' | 'usage'
export type InsightsSessionMode = 'unknown' | 'owner_fleet' | 'paired_single' | 'legacy_single'

export interface CpuMetrics {
  used_percent: number
  cores: number
}

export interface MemoryMetrics {
  used_bytes: number
  total_bytes: number
  available_bytes?: number | null
  limited?: boolean
}

export interface DiskMetrics {
  id: string
  label: string
  available_bytes: number
  total_bytes: number
}

export interface AgentCounts {
  working: number
  waiting: number
  queued: number
  terminal_known: boolean
}

export interface HostMetrics {
  runtime_id: string
  sampled_at_ms: number
  os: string
  arch: string
  server_version?: string
  cpu?: CpuMetrics | null
  memory?: MemoryMetrics | null
  disks?: DiskMetrics[]
  agents?: AgentCounts
}

export interface CostAmount {
  basis: 'reported' | 'estimated' | 'unavailable' | (string & {})
  currency: string
  micros: number
}

export interface UsageTotals {
  turns: number
  turns_measured: number
  turns_partial: number
  turns_with_cost: number
  input: number
  output: number
  cache_read: number
  cache_write: number
  reasoning: number
  cost: CostAmount[]
}

export interface ModelUsageRow {
  provider: string
  model: string
  totals: UsageTotals
}

export interface UsageSeriesPoint {
  start_ms: number
  provider: string
  tokens: number
  cost_estimated_micros: number
  cost_reported_micros: number
}

export interface UsageSummaryResult {
  runtime_id: string
  generated_at_ms: number
  since_ms: number
  from_ms?: number | null
  to_ms: number
  totals: UsageTotals
  models: ModelUsageRow[]
  series: UsageSeriesPoint[]
}

export interface MachineOverviewRow {
  runtime_id?: string | null
  profile_id?: string | null
  label: string
  local: boolean
  state: HostState
  message?: string | null
  last_ok_ms?: number | null
  sampled_at_ms?: number | null
  stale?: boolean
  pending?: boolean
  metrics?: HostMetrics | null
}

export interface MachinesOverviewResult {
  generated_at_ms: number
  restricted?: boolean
  hosts: MachineOverviewRow[]
}

export interface UsageWindow {
  id: string
  label: string
  used_percent?: number | null
  resets_at_ms?: number | null
  window_minutes?: number | null
  severity?: 'normal' | 'warning' | 'critical' | (string & {}) | null
  active?: boolean
  elapsed_percent?: number | null
  pace?: 'on_pace' | 'ahead' | 'under' | 'just_started' | 'reset_due' | (string & {}) | null
}

export interface UsageCredits {
  label: string
  enabled?: boolean | null
  used?: number | null
  limit?: number | null
  balance?: number | null
  currency?: string | null
  used_percent?: number | null
  unlimited?: boolean
  note?: string | null
}

export interface ProviderUsage {
  provider: string
  label: string
  status: 'ok' | 'not_signed_in' | 'not_supported' | 'unavailable' | 'error' | (string & {})
  message?: string | null
  plan?: string | null
  windows?: UsageWindow[]
  credits?: UsageCredits | null
  fetched_at_ms?: number
  stale?: boolean
  account_key?: string | null
}

export interface ProvidersUsageResult {
  runtime_id: string
  generated_at_ms: number
  providers: ProviderUsage[]
}

export interface MergedAccountLimit {
  account_id: string
  provider: string
  label: string
  status: string
  message?: string | null
  plan?: string | null
  windows: UsageWindow[]
  credits?: UsageCredits | null
  fetched_at_ms: number
  stale: boolean
  shared_uncertain: boolean
  machines: string[]
  machine_labels: string[]
}

export interface ProviderUsageRow {
  provider: string
  totals: UsageTotals
}

export interface MachineUsageRow {
  runtime_id: string
  label: string
  local: boolean
  totals: UsageTotals
}

export interface MeasuredOverview {
  since_ms: number
  from_ms?: number | null
  to_ms: number
  hosts_reporting: number
  hosts_total: number
  totals: UsageTotals
  by_provider: ProviderUsageRow[]
  by_model: ModelUsageRow[]
  by_machine: MachineUsageRow[]
  series: UsageSeriesPoint[]
}

export interface UsageOverviewHostStatus {
  runtime_id?: string | null
  profile_id?: string | null
  label: string
  local: boolean
  limits_state: HostState
  limits_message?: string | null
  limits_pending?: boolean
  limits_stale?: boolean
  measured_state: HostState
  measured_message?: string | null
  measured_pending?: boolean
  measured_stale?: boolean
  last_ok_ms?: number | null
}

export interface UsageOverviewResult {
  generated_at_ms: number
  restricted?: boolean
  range: string
  hosts: UsageOverviewHostStatus[]
  limits: MergedAccountLimit[]
  measured: MeasuredOverview
}

export interface InsightsCapabilities {
  loaded: boolean
  runtimeId: string | null
  serverVersion: string | null
  machineLabel: string
  fleetOverview: boolean
  hostMetrics: boolean
  usageSummary: boolean
  providersUsage: boolean
  pairedHint: boolean
}

export interface InsightsFilters {
  machine: string
  provider: string
  model: string
  range: UsageRange
  view: UsageViewMode
}

export const DEFAULT_INSIGHTS_FILTERS: InsightsFilters = {
  machine: '',
  provider: '',
  model: '',
  range: '7d',
  view: 'limits',
}

export interface StorageLike {
  getItem(key: string): string | null
  setItem(key: string, value: string): void
}

export type InsightsRpc = (
  method: string,
  params?: unknown,
  options?: { signal?: AbortSignal },
) => Promise<RpcEnvelope>

export interface MeasuredFilterTag {
  machine: string
  provider: string
  model: string
  range: UsageRange
}

export function sameMeasuredFilterTag(
  a: MeasuredFilterTag | null | undefined,
  b: MeasuredFilterTag | null | undefined,
): boolean {
  if (!a || !b) return false
  return (
    a.machine === b.machine &&
    a.provider === b.provider &&
    a.model === b.model &&
    a.range === b.range
  )
}

export function filterTagOf(filters: InsightsFilters): MeasuredFilterTag {
  return {
    machine: filters.machine,
    provider: filters.provider,
    model: filters.model,
    range: filters.range,
  }
}

/// Let plain Tab / Shift+Tab navigate Insights controls natively instead of
/// being captured by the global chat `focus_prompt` shortcut.
export function shouldPassTabThroughForInsights(
  event: Pick<KeyboardEvent, 'key' | 'ctrlKey' | 'metaKey' | 'altKey'>,
  insightsOpen: boolean,
  prefixMode: boolean,
): boolean {
  return (
    insightsOpen &&
    !prefixMode &&
    event.key === 'Tab' &&
    !event.ctrlKey &&
    !event.metaKey &&
    !event.altKey
  )
}

/// Capture-phase Escape handler for the Insights page: ignores open menus,
/// other modals/dialogs, and prefix mode; otherwise closes the machine sheet
/// first and the Insights page second.
export function handleInsightsEscape(
  event: Pick<KeyboardEvent, 'key' | 'defaultPrevented' | 'isComposing' | 'preventDefault' | 'stopPropagation'>,
  state: {
    blocked: boolean
    hasDrilldown: boolean
    closeDrilldown: () => void
    closePage: () => void
  },
): boolean {
  if (event.defaultPrevented || event.isComposing || event.key !== 'Escape') return false
  if (state.blocked) return false
  event.preventDefault()
  event.stopPropagation()
  if (state.hasDrilldown) state.closeDrilldown()
  else state.closePage()
  return true
}

export interface InsightsControllerDeps {
  rpc?: InsightsRpc
  now?: () => number
  tzOffsetMin?: () => number
  storage?: StorageLike | null
  hostname?: () => string
  initialCapabilities?: () => readonly string[] | null
  isDocumentVisible?: () => boolean
  setIntervalFn?: (fn: () => void, ms: number) => unknown
  clearIntervalFn?: (handle: unknown) => void
  onOpen?: () => void
}

// ---- Capability & error helpers ---------------------------------------------

export function defaultMachineLabel(hostname?: string | null): string {
  const cleaned = (hostname ?? '').trim()
  if (
    !cleaned ||
    cleaned === 'localhost' ||
    cleaned === '127.0.0.1' ||
    cleaned === '::1' ||
    cleaned === '[::1]'
  ) {
    return 'this machine'
  }
  const short = cleaned.includes('.') ? cleaned.split('.')[0] ?? cleaned : cleaned
  return short || 'this machine'
}

export function parseCapabilitiesEnvelope(
  envelope: RpcEnvelope | null | undefined,
  fallbackHostname?: string | null,
  fallbackCaps?: readonly string[] | null,
): InsightsCapabilities {
  const raw = unwrapResult<Record<string, unknown>>(envelope)
  const capList = Array.isArray(raw?.runtime_capabilities)
    ? raw.runtime_capabilities.filter((item): item is string => typeof item === 'string')
    : Array.isArray(fallbackCaps)
      ? [...fallbackCaps]
      : []

  const runtimeId = typeof raw?.runtime_id === 'string' && raw.runtime_id.trim()
    ? raw.runtime_id.trim()
    : null
  const serverVersion = typeof raw?.server_version === 'string' && raw.server_version.trim()
    ? raw.server_version.trim()
    : null
  const hostNameField =
    (typeof raw?.host_label === 'string' && raw.host_label.trim()) ||
    (typeof raw?.hostname === 'string' && raw.hostname.trim()) ||
    (typeof raw?.label === 'string' && raw.label.trim()) ||
    ''
  const pairedHint =
    raw?.session_kind === 'paired' ||
    raw?.auth_kind === 'pair' ||
    raw?.paired === true

  return {
    loaded: Boolean(raw),
    runtimeId,
    serverVersion,
    machineLabel: hostNameField || defaultMachineLabel(fallbackHostname),
    fleetOverview: capList.includes(CAP_FLEET_OVERVIEW),
    hostMetrics: capList.includes(CAP_HOST_METRICS),
    usageSummary: capList.includes(CAP_USAGE_SUMMARY),
    providersUsage: capList.includes(CAP_PROVIDERS_USAGE),
    pairedHint,
  }
}

export function rpcErrorCode(envelope: RpcEnvelope | null | undefined): string {
  if (!envelope) return ''
  const err = envelope.error
  if (typeof err === 'string') return err
  if (err && typeof err === 'object' && typeof err.code === 'string') return err.code
  return ''
}

export function rpcErrorMessage(envelope: RpcEnvelope | null | undefined): string {
  if (!envelope) return ''
  const err = envelope.error
  if (typeof err === 'string') return err
  if (err && typeof err === 'object' && typeof err.message === 'string') return err.message
  return ''
}

export function isForbiddenRpc(envelope: RpcEnvelope | null | undefined): boolean {
  const code = rpcErrorCode(envelope)
  return (
    code === 'forbidden' ||
    code === 'access_denied' ||
    code === 'paired_privacy_unavailable'
  )
}

export function isInsufficientScopeRpc(envelope: RpcEnvelope | null | undefined): boolean {
  return rpcErrorCode(envelope) === 'insufficient_scope'
}

export function isMethodUnavailableRpc(envelope: RpcEnvelope | null | undefined): boolean {
  const code = rpcErrorCode(envelope)
  return (
    code === 'unknown_method' ||
    code === 'method_not_found' ||
    code === 'capability_unavailable' ||
    code === 'unsupported'
  )
}

export function machineRowKey(row: Pick<MachineOverviewRow, 'runtime_id' | 'profile_id' | 'label'>): string {
  return row.runtime_id || row.profile_id || row.label
}

export function resolveMachineFilterOptions(
  hosts: readonly Pick<MachineOverviewRow, 'runtime_id' | 'profile_id' | 'label'>[],
  usageHosts: readonly Pick<UsageOverviewHostStatus, 'runtime_id' | 'profile_id' | 'label'>[],
  activeMachine: string,
): Array<{ id: string; label: string }> {
  const map = new Map<string, string>()
  for (const h of hosts) {
    const id = h.runtime_id || h.profile_id || ''
    if (id) map.set(id, h.label)
  }
  for (const h of usageHosts) {
    const id = h.runtime_id || h.profile_id || ''
    if (id && !map.has(id)) map.set(id, h.label)
  }
  if (activeMachine && !map.has(activeMachine)) {
    map.set(activeMachine, activeMachine)
  }
  return [...map.entries()].map(([id, label]) => ({ id, label }))
}

export function shouldShowMachineFilter(
  mode: InsightsSessionMode,
  optionsCount: number,
  activeMachine: string,
): boolean {
  return Boolean(activeMachine) || (mode === 'owner_fleet' && optionsCount > 1)
}

// ---- Filter persistence -----------------------------------------------------

function resolveStorage(explicit?: StorageLike | null): StorageLike | null {
  if (explicit !== undefined) return explicit
  if (typeof window === 'undefined') return null
  try {
    return window.localStorage
  } catch {
    return null
  }
}

const VALID_RANGES = new Set<UsageRange>(['24h', '7d', '30d', 'all'])
const VALID_VIEWS = new Set<UsageViewMode>(['limits', 'tokens', 'cost'])

export function loadInsightsFilters(storage?: StorageLike | null): InsightsFilters {
  const target = resolveStorage(storage)
  if (!target) return { ...DEFAULT_INSIGHTS_FILTERS }
  try {
    const raw = target.getItem(INSIGHTS_FILTERS_STORAGE_KEY)
    if (!raw) return { ...DEFAULT_INSIGHTS_FILTERS }
    const parsed = JSON.parse(raw) as Record<string, unknown> | null
    if (!parsed || typeof parsed !== 'object') return { ...DEFAULT_INSIGHTS_FILTERS }
    const range = typeof parsed.range === 'string' && VALID_RANGES.has(parsed.range as UsageRange)
      ? (parsed.range as UsageRange)
      : DEFAULT_INSIGHTS_FILTERS.range
    const view = typeof parsed.view === 'string' && VALID_VIEWS.has(parsed.view as UsageViewMode)
      ? (parsed.view as UsageViewMode)
      : DEFAULT_INSIGHTS_FILTERS.view
    const provider = typeof parsed.provider === 'string' ? parsed.provider : ''
    const model = provider && typeof parsed.model === 'string' ? parsed.model : ''
    return {
      machine: typeof parsed.machine === 'string' ? parsed.machine : '',
      provider,
      model,
      range,
      view,
    }
  } catch {
    return { ...DEFAULT_INSIGHTS_FILTERS }
  }
}

export function saveInsightsFilters(filters: InsightsFilters, storage?: StorageLike | null): void {
  const target = resolveStorage(storage)
  if (!target) return
  try {
    target.setItem(INSIGHTS_FILTERS_STORAGE_KEY, JSON.stringify(filters))
  } catch {
    // Storage can be unavailable or full in hardened/private browser contexts.
  }
}

// ---- Empty & normalisation helpers ------------------------------------------

export function emptyTotals(): UsageTotals {
  return {
    turns: 0,
    turns_measured: 0,
    turns_partial: 0,
    turns_with_cost: 0,
    input: 0,
    output: 0,
    cache_read: 0,
    cache_write: 0,
    reasoning: 0,
    cost: [],
  }
}

export function emptyMeasuredOverview(hostsTotal = 0): MeasuredOverview {
  return {
    since_ms: 0,
    from_ms: null,
    to_ms: 0,
    hosts_reporting: 0,
    hosts_total: hostsTotal,
    totals: emptyTotals(),
    by_provider: [],
    by_model: [],
    by_machine: [],
    series: [],
  }
}

export function totalTokensOf(totals: UsageTotals | null | undefined): number {
  if (!totals) return 0
  return (
    Math.max(0, totals.input || 0) +
    Math.max(0, totals.output || 0) +
    Math.max(0, totals.cache_read || 0) +
    Math.max(0, totals.cache_write || 0)
  )
}

function addCostLists(a: readonly CostAmount[], b: readonly CostAmount[]): CostAmount[] {
  const map = new Map<string, CostAmount>()
  for (const item of [...a, ...b]) {
    if (!item || typeof item.basis !== 'string' || typeof item.currency !== 'string') continue
    if (!Number.isFinite(item.micros)) continue
    const key = `${item.basis}\u0000${item.currency}`
    const prev = map.get(key)
    if (prev) prev.micros += item.micros
    else map.set(key, { basis: item.basis, currency: item.currency, micros: item.micros })
  }
  return [...map.values()].sort((x, y) => {
    const bc = x.basis.localeCompare(y.basis)
    return bc !== 0 ? bc : x.currency.localeCompare(y.currency)
  })
}

export function sumUsageTotals(rows: readonly UsageTotals[]): UsageTotals {
  const out = emptyTotals()
  let costs: CostAmount[] = []
  for (const row of rows) {
    out.turns += row.turns || 0
    out.turns_measured += row.turns_measured || 0
    out.turns_partial += row.turns_partial || 0
    out.turns_with_cost += row.turns_with_cost || 0
    out.input += row.input || 0
    out.output += row.output || 0
    out.cache_read += row.cache_read || 0
    out.cache_write += row.cache_write || 0
    out.reasoning += row.reasoning || 0
    costs = addCostLists(costs, row.cost ?? [])
  }
  out.cost = costs
  return out
}

/// Strictly separates reported vs estimated costs (never sums them together).
export function splitCostAmounts(costs: readonly CostAmount[] | null | undefined): {
  reported: CostAmount[]
  estimated: CostAmount[]
} {
  const reported: CostAmount[] = []
  const estimated: CostAmount[] = []
  for (const entry of costs ?? []) {
    if (!entry || !Number.isFinite(entry.micros) || entry.micros === 0) continue
    if (entry.basis === 'reported') reported.push(entry)
    else if (entry.basis === 'estimated') estimated.push(entry)
  }
  return { reported, estimated }
}

// ---- Single-host adapters (paired browser & older daemons) ------------------

export function buildSingleHostLimits(
  usage: ProvidersUsageResult | null,
  machineId: string,
  machineLabel: string,
  nowMs: number,
  providerFilter?: string | null,
): MergedAccountLimit[] {
  if (!usage || !Array.isArray(usage.providers)) return []
  const needle = (providerFilter ?? '').trim().toLowerCase()
  const ordinals = new Map<string, number>()
  const out: MergedAccountLimit[] = []
  for (const row of usage.providers) {
    if (needle && row.provider.toLowerCase() !== needle) continue
    const nextOrd = (ordinals.get(row.provider) ?? 0) + 1
    ordinals.set(row.provider, nextOrd)
    const windows = (row.windows ?? []).map((win) => {
      const pres = computeWindowPresentation(win, nowMs)
      return {
        ...win,
        elapsed_percent: win.elapsed_percent ?? pres.elapsedPercent,
        pace: pres.pace ?? win.pace ?? null,
      }
    })
    out.push({
      account_id: `${row.provider}-${nextOrd}`,
      provider: row.provider,
      label: row.label || row.provider,
      status: row.status,
      message: row.message ?? null,
      plan: row.plan ?? null,
      windows,
      credits: row.credits ?? null,
      fetched_at_ms: row.fetched_at_ms ?? usage.generated_at_ms ?? 0,
      stale: Boolean(row.stale),
      shared_uncertain: false,
      machines: [machineId],
      machine_labels: [machineLabel],
    })
  }
  return out
}

export function buildSingleHostMeasured(
  summary: UsageSummaryResult | null,
  machineId: string,
  machineLabel: string,
  providerFilter?: string | null,
  modelFilter?: string | null,
): MeasuredOverview {
  if (!summary) {
    return {
      since_ms: 0,
      from_ms: null,
      to_ms: 0,
      hosts_reporting: 0,
      hosts_total: 1,
      totals: emptyTotals(),
      by_provider: [],
      by_model: [],
      by_machine: [],
      series: [],
    }
  }
  const pf = (providerFilter ?? '').trim().toLowerCase()
  const mf = (modelFilter ?? '').trim().toLowerCase()
  const hasFilters = Boolean(pf || mf)

  const filteredModels = (summary.models ?? []).filter((row) => {
    if (pf && row.provider.toLowerCase() !== pf) return false
    if (mf && row.model.toLowerCase() !== mf) return false
    return true
  })

  const totals = hasFilters
    ? sumUsageTotals(filteredModels.map((row) => row.totals))
    : summary.totals ?? emptyTotals()

  const provMap = new Map<string, UsageTotals[]>()
  for (const row of filteredModels) {
    const list = provMap.get(row.provider) ?? []
    list.push(row.totals)
    provMap.set(row.provider, list)
  }
  const by_provider: ProviderUsageRow[] = [...provMap.entries()]
    .map(([provider, list]) => ({ provider, totals: sumUsageTotals(list) }))
    .sort((a, b) => totalTokensOf(b.totals) - totalTokensOf(a.totals) || a.provider.localeCompare(b.provider))

  const by_model = [...filteredModels].sort(
    (a, b) =>
      totalTokensOf(b.totals) - totalTokensOf(a.totals) ||
      a.provider.localeCompare(b.provider) ||
      a.model.localeCompare(b.model),
  )

  const series = mf
    ? []
    : (summary.series ?? [])
      .filter((pt) => !pf || pt.provider.toLowerCase() === pf)
      .sort((a, b) => a.start_ms - b.start_ms || a.provider.localeCompare(b.provider))

  return {
    since_ms: summary.since_ms ?? 0,
    from_ms: summary.from_ms ?? null,
    to_ms: summary.to_ms ?? summary.generated_at_ms ?? 0,
    hosts_reporting: 1,
    hosts_total: 1,
    totals,
    by_provider,
    by_model,
    by_machine: [{ runtime_id: summary.runtime_id || machineId, label: machineLabel, local: true, totals }],
    series,
  }
}

// ---- Pace, severity & agenda presentation -----------------------------------

export interface WindowPresentation {
  usedPercent: number | null
  leftPercent: number | null
  elapsedPercent: number | null
  evenLeftPercent: number | null
  pace: 'on_pace' | 'ahead' | 'under' | 'just_started' | 'reset_due' | null
  paceText: string | null
  exhaustAtMs: number | null
  severity: 'normal' | 'warning' | 'critical'
  resetDue: boolean
}

function clamp(value: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, value))
}

function round1(value: number): number {
  return Math.round(value * 10) / 10
}

export function computeWindowPresentation(window: UsageWindow, nowMs: number): WindowPresentation {
  const rawUsed = window.used_percent
  const hasUsed = typeof rawUsed === 'number' && Number.isFinite(rawUsed)
  const usedPercent = hasUsed ? round1(clamp(rawUsed, 0, 100)) : null
  const leftPercent = hasUsed ? round1(clamp(100 - rawUsed, 0, 100)) : null

  const resetsAt = typeof window.resets_at_ms === 'number' && Number.isFinite(window.resets_at_ms)
    ? window.resets_at_ms
    : null
  const windowMins = typeof window.window_minutes === 'number' && Number.isFinite(window.window_minutes)
    ? window.window_minutes
    : null

  const baseSeverity = (): 'normal' | 'warning' | 'critical' => {
    const sev = window.severity
    if (sev === 'critical') return 'critical'
    if (sev === 'warning') return 'warning'
    if (sev === 'normal') return 'normal'
    if (leftPercent === null) return 'normal'
    if (leftPercent <= 10) return 'critical'
    if (leftPercent <= 25) return 'warning'
    return 'normal'
  }

  // Local clock passing reset time always supersedes stale cached % without a network call.
  if (resetsAt !== null && resetsAt <= nowMs) {
    return {
      usedPercent,
      leftPercent,
      elapsedPercent: 100,
      evenLeftPercent: 0,
      pace: 'reset_due',
      paceText: 'Reset due · refresh',
      exhaustAtMs: null,
      severity: 'normal',
      resetDue: true,
    }
  }

  if (window.pace === 'reset_due') {
    return {
      usedPercent,
      leftPercent,
      elapsedPercent: 100,
      evenLeftPercent: 0,
      pace: 'reset_due',
      paceText: 'Reset due · refresh',
      exhaustAtMs: null,
      severity: 'normal',
      resetDue: true,
    }
  }

  let elapsedPercent: number | null =
    typeof window.elapsed_percent === 'number' && Number.isFinite(window.elapsed_percent)
      ? round1(clamp(window.elapsed_percent, 0, 100))
      : null
  const rawPace = window.pace
  let pace: WindowPresentation['pace'] =
    rawPace === 'on_pace'
      ? 'on_pace'
      : rawPace === 'ahead'
        ? 'ahead'
        : rawPace === 'under'
          ? 'under'
          : rawPace === 'just_started'
            ? 'just_started'
            : null
  let exhaustAtMs: number | null = null

  const canComputeWindow =
    hasUsed && resetsAt !== null && windowMins !== null && windowMins > 0 && windowMins <= MINUTES_PER_WEEK

  if (canComputeWindow) {
    const windowMs = windowMins * 60_000
    const startMs = resetsAt - windowMs
    const elapsedMs = nowMs - startMs
    if (elapsedMs <= 0) {
      elapsedPercent = 0
      pace = 'just_started'
    } else {
      const elapsedExact = clamp((elapsedMs / windowMs) * 100, 0, 100)
      elapsedPercent = round1(elapsedExact)
      if (elapsedExact < 2) {
        pace = 'just_started'
      } else {
        const delta = rawUsed - elapsedExact
        if (Math.abs(delta) <= 5) {
          pace = 'on_pace'
        } else if (delta > 5) {
          pace = 'ahead'
          if (rawUsed > 0 && rawUsed < 100) {
            const ratePerMs = rawUsed / elapsedMs
            if (ratePerMs > 0) {
              const remMs = (100 - rawUsed) / ratePerMs
              if (Number.isFinite(remMs) && remMs > 0 && remMs < windowMs) {
                const candidate = Math.round(nowMs + remMs)
                if (candidate > nowMs && candidate < resetsAt) exhaustAtMs = candidate
              }
            }
          }
        } else {
          pace = 'under'
        }
      }
    }
  }

  const evenLeftPercent = elapsedPercent !== null ? round1(clamp(100 - elapsedPercent, 0, 100)) : null

  let paceText: string | null = null
  if (pace === 'just_started') {
    paceText = 'Window just started'
  } else if (pace === 'on_pace') {
    paceText = 'On pace'
  } else if (pace === 'ahead') {
    const evenStr = evenLeftPercent !== null ? ` · even pace leaves ${Math.round(evenLeftPercent)}% now` : ''
    const projStr = exhaustAtMs !== null ? ` · At this rate, runs out around ${formatResetTime(exhaustAtMs, nowMs)}` : ''
    paceText = `Ahead of pace${evenStr}${projStr}`
  } else if (pace === 'under') {
    const evenStr = evenLeftPercent !== null ? ` · even pace leaves ${Math.round(evenLeftPercent)}% now` : ''
    paceText = `Under pace${evenStr}`
  }

  return {
    usedPercent,
    leftPercent,
    elapsedPercent,
    evenLeftPercent,
    pace,
    paceText,
    exhaustAtMs,
    severity: baseSeverity(),
    resetDue: false,
  }
}

export type AgendaBucket = 'Today' | 'Tomorrow' | 'This week' | 'Later'

export interface ResetAgendaItem {
  id: string
  accountId: string
  provider: string
  providerLabel: string
  windowId: string
  windowLabel: string
  resetsAtMs: number
  leftPercent: number | null
  usedPercent: number | null
  resetDue: boolean
  severity: 'normal' | 'warning' | 'critical'
  machineLabels: string[]
  bucket: AgendaBucket
}

export interface ResetAgendaGroup {
  bucket: AgendaBucket
  items: ResetAgendaItem[]
}

function startOfLocalDayMs(ms: number): number {
  const date = new Date(ms)
  return new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime()
}

export function classifyResetBucket(resetsAtMs: number, nowMs: number): AgendaBucket {
  const todayStart = startOfLocalDayMs(nowMs)
  const tomorrowStart = todayStart + 86_400_000
  const dayAfterStart = tomorrowStart + 86_400_000
  const weekEnd = todayStart + 7 * 86_400_000
  if (resetsAtMs < tomorrowStart) return 'Today'
  if (resetsAtMs < dayAfterStart) return 'Tomorrow'
  if (resetsAtMs < weekEnd) return 'This week'
  return 'Later'
}

export function groupResetsAgenda(
  limits: readonly MergedAccountLimit[],
  nowMs: number,
): { items: ResetAgendaItem[]; groups: ResetAgendaGroup[] } {
  const items: ResetAgendaItem[] = []
  for (const account of limits) {
    for (const win of account.windows ?? []) {
      if (typeof win.resets_at_ms !== 'number' || !Number.isFinite(win.resets_at_ms)) continue
      const pres = computeWindowPresentation(win, nowMs)
      items.push({
        id: `${account.account_id}:${win.id}`,
        accountId: account.account_id,
        provider: account.provider,
        providerLabel: account.label || account.provider,
        windowId: win.id,
        windowLabel: win.label || win.id,
        resetsAtMs: win.resets_at_ms,
        leftPercent: pres.leftPercent,
        usedPercent: pres.usedPercent,
        resetDue: pres.resetDue,
        severity: pres.severity,
        machineLabels: account.machine_labels ?? [],
        bucket: classifyResetBucket(win.resets_at_ms, nowMs),
      })
    }
  }
  items.sort((a, b) => a.resetsAtMs - b.resetsAtMs || a.id.localeCompare(b.id))

  const order: AgendaBucket[] = ['Today', 'Tomorrow', 'This week', 'Later']
  const groups: ResetAgendaGroup[] = []
  for (const bucket of order) {
    const matching = items.filter((item) => item.bucket === bucket)
    if (matching.length > 0) groups.push({ bucket, items: matching })
  }
  return { items, groups }
}

// ---- Formatting & state text helpers ----------------------------------------

export function hostStateText(
  state: HostState,
  opts: {
    message?: string | null
    lastOkMs?: number | null
    sampledAtMs?: number | null
    nowMs?: number
  } = {},
): string {
  const nowMs = opts.nowMs ?? Date.now()
  switch (state) {
    case 'ok':
      return ''
    case 'connecting':
      return 'Connecting…'
    case 'offline':
      return opts.lastOkMs
        ? `Offline · last seen ${formatRelativeAge(opts.lastOkMs, nowMs)}`
        : 'Offline'
    case 'unresponsive': {
      const refMs = opts.sampledAtMs ?? opts.lastOkMs
      return refMs ? `Not answering · values from ${formatClockTime(refMs)}` : 'Not answering'
    }
    case 'access_revoked':
      return 'Access removed. Pair again'
    case 'identity_changed':
      return "This isn't the machine you paired. Review"
    case 'no_permission':
      return "This pairing can't read machine status"
    case 'needs_update':
      return 'Update Verde on this machine'
    case 'needs_app':
      return 'Connects from the desktop app'
    default:
      return opts.message || state
  }
}

export function meterTone(kind: 'cpu' | 'memory' | 'disk', valuePercent: number): 'normal' | 'critical' {
  if (!Number.isFinite(valuePercent)) return 'normal'
  if (kind === 'disk') return valuePercent <= 10 ? 'critical' : 'normal'
  return valuePercent >= 90 ? 'critical' : 'normal'
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return '—'
  if (bytes === 0) return '0 B'
  const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB']
  let value = bytes
  let idx = 0
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024
    idx += 1
  }
  const digits = value >= 100 || idx === 0 ? 0 : 1
  return `${value.toFixed(digits)} ${units[idx]}`
}

export function formatTokens(count: number): string {
  if (!Number.isFinite(count) || count < 0) return '—'
  if (count >= 1_000_000_000) return `${(count / 1_000_000_000).toFixed(2)}B`
  if (count >= 1_000_000) return `${(count / 1_000_000).toFixed(count >= 100_000_000 ? 0 : 1)}M`
  if (count >= 10_000) return `${(count / 1_000).toFixed(0)}k`
  if (count >= 1_000) return `${(count / 1_000).toFixed(1)}k`
  return String(Math.round(count))
}

export function formatCostMicros(micros: number, currency = 'USD'): string {
  if (!Number.isFinite(micros)) return '—'
  const major = micros / 1_000_000
  const sym = currencySymbol(currency)
  if (major > 0 && major < 0.01) return `< ${sym}0.01`
  const formatted = major.toLocaleString(undefined, {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  })
  return sym ? `${sym}${formatted}` : `${formatted} ${currency}`
}

export function formatMajorCurrency(amount: number, currency?: string | null): string {
  if (!Number.isFinite(amount)) return '—'
  if (!currency) return `${amount.toLocaleString(undefined, { maximumFractionDigits: 2 })} credits`
  const sym = currencySymbol(currency)
  const formatted = amount.toLocaleString(undefined, {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  })
  return sym ? `${sym}${formatted}` : `${formatted} ${currency}`
}

function currencySymbol(currency: string): string {
  switch (currency.toUpperCase()) {
    case 'USD':
      return '$'
    case 'EUR':
      return '€'
    case 'GBP':
      return '£'
    case 'JPY':
      return '¥'
    default:
      return ''
  }
}

export function formatClockTime(ms: number): string {
  const date = new Date(ms)
  const hh = String(date.getHours()).padStart(2, '0')
  const mm = String(date.getMinutes()).padStart(2, '0')
  return `${hh}:${mm}`
}

export function formatRelativeAge(ms: number, nowMs: number): string {
  const diffSec = Math.max(0, Math.floor((nowMs - ms) / 1000))
  if (diffSec < 45) return 'just now'
  const diffMin = Math.floor(diffSec / 60)
  if (diffMin < 60) return `${diffMin}m ago`
  const diffHr = Math.floor(diffMin / 60)
  if (diffHr < 24) return `${diffHr}h ago`
  const diffDay = Math.floor(diffHr / 24)
  return `${diffDay}d ago`
}

export function formatCountdown(resetsAtMs: number, nowMs: number): string {
  const diffMs = resetsAtMs - nowMs
  if (diffMs <= 0) return 'Reset due'
  const totalMin = Math.max(1, Math.round(diffMs / 60_000))
  if (totalMin < 60) return `${totalMin}m`
  const totalHr = Math.floor(totalMin / 60)
  const remMin = totalMin % 60
  if (totalHr < 24) return remMin > 0 ? `${totalHr}h ${remMin}m` : `${totalHr}h`
  const days = Math.floor(totalHr / 24)
  const remHr = totalHr % 24
  return remHr > 0 ? `${days}d ${remHr}h` : `${days}d`
}

export function formatResetTime(ms: number, nowMs: number): string {
  const bucket = classifyResetBucket(ms, nowMs)
  const clock = formatClockTime(ms)
  if (bucket === 'Today') return clock
  if (bucket === 'Tomorrow') return `Tomorrow ${clock}`
  const date = new Date(ms)
  if (bucket === 'This week') {
    const weekday = date.toLocaleDateString(undefined, { weekday: 'short' })
    return `${weekday} ${clock}`
  }
  const dayMonth = date.toLocaleDateString(undefined, { day: 'numeric', month: 'short' })
  return `${dayMonth} ${clock}`
}

export function formatSinceDate(sinceMs: number, nowMs: number): string {
  if (!sinceMs || !Number.isFinite(sinceMs)) return 'today'
  if (startOfLocalDayMs(sinceMs) === startOfLocalDayMs(nowMs)) return 'today'
  return new Date(sinceMs).toLocaleDateString(undefined, { day: 'numeric', month: 'short' })
}

export function formatBucketLabel(startMs: number, range: UsageRange): string {
  const date = new Date(startMs)
  if (range === '24h') return formatClockTime(startMs)
  if (range === 'all') return date.toLocaleDateString(undefined, { month: 'short', year: '2-digit' })
  return date.toLocaleDateString(undefined, { day: 'numeric', month: 'short' })
}

// ---- Reactive controller ----------------------------------------------------

export function createInsightsController(deps: InsightsControllerDeps = {}) {
  const rpc: InsightsRpc = deps.rpc ?? ((method, params) => fetchRpc(method, params))
  const now = deps.now ?? (() => Date.now())
  const tzOffsetMin = deps.tzOffsetMin ?? (() => -new Date().getTimezoneOffset())
  const getHostname = deps.hostname ?? (() => (typeof location !== 'undefined' ? location.hostname : ''))
  const getInitialCaps = deps.initialCapabilities ?? (() => runtimeCapabilities())
  const isDocVisible = deps.isDocumentVisible ?? (() => {
    if (typeof document === 'undefined') return true
    if (document.visibilityState === 'hidden') return false
    if (typeof document.hasFocus === 'function') return document.hasFocus()
    return true
  })
  const startInterval = deps.setIntervalFn ?? ((fn, ms) => globalThis.setInterval(fn, ms))
  const stopInterval = deps.clearIntervalFn ?? ((handle) => globalThis.clearInterval(handle as ReturnType<typeof setInterval>))

  const [isOpen, setIsOpen] = createSignal(false)
  const [sectionTab, setSectionTab] = createSignal<InsightsSectionTab>('machines')
  const [selectedMachineKey, setSelectedMachineKey] = createSignal<string | null>(null)
  const [filters, setFiltersSignal] = createSignal<InsightsFilters>(loadInsightsFilters(deps.storage))
  const [capabilities, setCapabilities] = createSignal<InsightsCapabilities>({
    loaded: false,
    runtimeId: null,
    serverVersion: null,
    machineLabel: defaultMachineLabel(getHostname()),
    fleetOverview: false,
    hostMetrics: false,
    usageSummary: false,
    providersUsage: false,
    pairedHint: false,
  })
  const [mode, setMode] = createSignal<InsightsSessionMode>('unknown')
  const [machines, setMachines] = createSignal<MachinesOverviewResult | null>(null)
  const [usage, setUsage] = createSignal<UsageOverviewResult | null>(null)
  const [measuredFilterTag, setMeasuredFilterTag] = createSignal<MeasuredFilterTag | null>(null)
  const [machinesLoading, setMachinesLoading] = createSignal(false)
  const [limitsLoading, setLimitsLoading] = createSignal(false)
  const [measuredLoading, setMeasuredLoading] = createSignal(false)
  const usageLoading = () => limitsLoading() || measuredLoading()
  const [refreshing, setRefreshing] = createSignal(false)
  const [machinesError, setMachinesError] = createSignal<string | null>(null)
  const [limitsError, setLimitsError] = createSignal<string | null>(null)
  const [measuredError, setMeasuredError] = createSignal<string | null>(null)
  const usageError = () => (filters().view === 'limits' ? limitsError() : measuredError())
  const measuredReady = () => sameMeasuredFilterTag(measuredFilterTag(), filterTagOf(filters()))
  const [nowMs, setNowMs] = createSignal(now())
  const [lastMachinesFetchMs, setLastMachinesFetchMs] = createSignal<number | null>(null)
  const [lastLimitsFetchMs, setLastLimitsFetchMs] = createSignal<number | null>(null)
  const [lastUpdatedMs, setLastUpdatedMs] = createSignal<number | null>(null)

  // Cached single-host parts so updating limits doesn't wipe measured (and vice versa).
  let cachedSingleMetrics: HostMetrics | null = null
  let cachedSingleMetricsOkMs: number | null = null
  let cachedSingleLimits: ProvidersUsageResult | null = null
  let cachedSingleLimitsState: { state: HostState; message: string | null; stale: boolean } = {
    state: 'ok',
    message: null,
    stale: false,
  }
  let cachedSingleMeasured: UsageSummaryResult | null = null
  let cachedSingleMeasuredTag: MeasuredFilterTag | null = null
  let cachedSingleMeasuredState: { state: HostState; message: string | null; stale: boolean } = {
    state: 'ok',
    message: null,
    stale: false,
  }

  let machinesGen = 0
  let limitsGen = 0
  let measuredGen = 0
  let capsPromise: Promise<{ caps: InsightsCapabilities; failed: boolean; errorMessage: string | null }> | null = null
  const activeControllers = new Set<AbortController>()
  let metricsTimer: unknown = null
  let limitsTimer: unknown = null
  let tickTimer: unknown = null
  let docFocused = isDocVisible()

  const abortInFlight = () => {
    for (const controller of [...activeControllers]) {
      activeControllers.delete(controller)
      try {
        controller.abort()
      } catch {
        // Ignore abort errors on already-settled controllers.
      }
    }
  }

  const callRpcAbortable = async (
    method: string,
    params: unknown,
  ): Promise<RpcEnvelope | null> => {
    const controller = new AbortController()
    activeControllers.add(controller)
    try {
      return await new Promise<RpcEnvelope | null>((resolve, reject) => {
        if (controller.signal.aborted) {
          resolve(null)
          return
        }
        const onAbort = () => resolve(null)
        controller.signal.addEventListener('abort', onAbort, { once: true })
        rpc(method, params, { signal: controller.signal }).then(
          (result) => {
            controller.signal.removeEventListener('abort', onAbort)
            resolve(controller.signal.aborted ? null : result)
          },
          (err) => {
            controller.signal.removeEventListener('abort', onAbort)
            if (controller.signal.aborted) resolve(null)
            else reject(err)
          },
        )
      })
    } finally {
      activeControllers.delete(controller)
    }
  }

  const singleHostCaption = (): string | null => {
    const currentMode = mode()
    if (currentMode !== 'paired_single' && currentMode !== 'legacy_single') return null
    return `This browser sees only ${capabilities().machineLabel}`
  }

  const clearTimers = () => {
    if (metricsTimer !== null) {
      stopInterval(metricsTimer)
      metricsTimer = null
    }
    if (limitsTimer !== null) {
      stopInterval(limitsTimer)
      limitsTimer = null
    }
    if (tickTimer !== null) {
      stopInterval(tickTimer)
      tickTimer = null
    }
  }

  const pollingActive = () => metricsTimer !== null || limitsTimer !== null || tickTimer !== null

  const syncPolling = () => {
    const shouldPoll = isOpen() && docFocused
    if (!shouldPoll) {
      clearTimers()
      return
    }
    if (metricsTimer === null) {
      metricsTimer = startInterval(() => {
        if (!isOpen() || !docFocused) return
        void loadMachines(false)
      }, METRICS_POLL_MS)
    }
    if (limitsTimer === null) {
      limitsTimer = startInterval(() => {
        if (!isOpen() || !docFocused) return
        void loadUsage('limits', false)
      }, LIMITS_POLL_MS)
    }
    if (tickTimer === null) {
      tickTimer = startInterval(() => {
        if (!isOpen() || !docFocused) return
        setNowMs(now())
      }, COUNTDOWN_TICK_MS)
    }
  }

  const ensureCapabilities = async (
    force = false,
  ): Promise<{ caps: InsightsCapabilities; failed: boolean; errorMessage: string | null }> => {
    if (!force && capabilities().loaded) {
      return { caps: capabilities(), failed: false, errorMessage: null }
    }
    if (!force && capsPromise) return capsPromise
    let job!: Promise<{ caps: InsightsCapabilities; failed: boolean; errorMessage: string | null }>
    job = (async () => {
      try {
        const env = await rpc('core.capabilities', {})
        const raw = unwrapResult<Record<string, unknown>>(env)
        if (!raw || env.error || env.ok === false) {
          // Explicit method-unavailable means an ancient daemon without core.capabilities.
          if (isMethodUnavailableRpc(env)) {
            const fallback = parseCapabilitiesEnvelope(null, getHostname(), getInitialCaps())
            const resolved: InsightsCapabilities = { ...fallback, loaded: true }
            setCapabilities(resolved)
            if (resolved.fleetOverview) {
              if (mode() === 'legacy_single') setMode('unknown')
            } else if (mode() !== 'paired_single') {
              setMode('legacy_single')
            }
            return { caps: resolved, failed: false, errorMessage: null }
          }
          // Transient RPC error: never mark loaded or stick in legacy_single.
          const fallback = parseCapabilitiesEnvelope(null, getHostname(), getInitialCaps())
          if (fallback.fleetOverview && mode() === 'legacy_single') setMode('unknown')
          return {
            caps: { ...fallback, loaded: false },
            failed: true,
            errorMessage: rpcErrorMessage(env) || 'Could not check machine capabilities',
          }
        }
        const parsed = parseCapabilitiesEnvelope(env, getHostname(), getInitialCaps())
        setCapabilities(parsed)
        if (parsed.pairedHint) {
          setMode('paired_single')
        } else if (parsed.fleetOverview) {
          // Recover from any earlier legacy_single state when fleet.overview.v1 is present.
          if (mode() === 'legacy_single') setMode('unknown')
        } else if (mode() !== 'paired_single') {
          setMode('legacy_single')
        }
        return { caps: parsed, failed: false, errorMessage: null }
      } catch (err) {
        // Transient network error: do NOT mark loaded and do NOT set legacy_single.
        const fallback = parseCapabilitiesEnvelope(null, getHostname(), getInitialCaps())
        if (fallback.fleetOverview && mode() === 'legacy_single') setMode('unknown')
        return {
          caps: { ...fallback, loaded: false },
          failed: true,
          errorMessage: err instanceof Error ? err.message : 'Could not check machine capabilities',
        }
      } finally {
        if (capsPromise === job) capsPromise = null
      }
    })()
    capsPromise = job
    return job
  }

  const buildSingleHostUsageView = (caps: InsightsCapabilities, currentFilters: InsightsFilters): UsageOverviewResult => {
    const ts = now()
    const machineId = caps.runtimeId || cachedSingleLimits?.runtime_id || cachedSingleMeasured?.runtime_id || 'local'
    const machineLabel = caps.machineLabel
    const limits = buildSingleHostLimits(cachedSingleLimits, machineId, machineLabel, ts, currentFilters.provider)
    const currentTag = filterTagOf(currentFilters)
    const matchingMeasured = sameMeasuredFilterTag(cachedSingleMeasuredTag, currentTag)
      ? cachedSingleMeasured
      : null
    const measured = matchingMeasured
      ? buildSingleHostMeasured(
          matchingMeasured,
          machineId,
          machineLabel,
          currentFilters.provider,
          currentFilters.model,
        )
      : emptyMeasuredOverview(1)
    return {
      generated_at_ms: ts,
      restricted: false,
      range: currentFilters.range,
      hosts: [{
        runtime_id: machineId,
        profile_id: null,
        label: machineLabel,
        local: true,
        limits_state: cachedSingleLimitsState.state,
        limits_message: cachedSingleLimitsState.message,
        limits_pending: false,
        limits_stale: cachedSingleLimitsState.stale,
        measured_state: cachedSingleMeasuredState.state,
        measured_message: cachedSingleMeasuredState.message,
        measured_pending: false,
        measured_stale: cachedSingleMeasuredState.stale,
        last_ok_ms: cachedSingleMetricsOkMs,
      }],
      limits,
      measured,
    }
  }

  const loadSingleHostMachines = async (caps: InsightsCapabilities, gen: number): Promise<void> => {
    const ts = now()
    const machineId = caps.runtimeId || cachedSingleMetrics?.runtime_id || 'local'
    if (!caps.hostMetrics) {
      if (gen !== machinesGen) return
      setMachinesError(null)
      setMachines({
        generated_at_ms: ts,
        hosts: [{
          runtime_id: machineId,
          label: caps.machineLabel,
          local: true,
          state: 'needs_update',
          message: 'Update Verde on this machine',
          last_ok_ms: null,
          sampled_at_ms: null,
          stale: false,
          pending: false,
          metrics: null,
        }],
      })
      setLastMachinesFetchMs(ts)
      setLastUpdatedMs(ts)
      return
    }
    try {
      const response = await callRpcAbortable('host.metrics', {})
      if (!response || gen !== machinesGen) return
      if (isInsufficientScopeRpc(response)) {
        setMachinesError(null)
        setMachines({
          generated_at_ms: ts,
          hosts: [{
            runtime_id: machineId,
            label: caps.machineLabel,
            local: true,
            state: 'no_permission',
            message: "This pairing can't read machine status",
            last_ok_ms: cachedSingleMetricsOkMs,
            sampled_at_ms: cachedSingleMetrics?.sampled_at_ms ?? null,
            stale: Boolean(cachedSingleMetrics),
            pending: false,
            metrics: cachedSingleMetrics,
          }],
        })
        setLastMachinesFetchMs(ts)
        return
      }
      if (isMethodUnavailableRpc(response)) {
        setMachinesError(null)
        setMachines({
          generated_at_ms: ts,
          hosts: [{
            runtime_id: machineId,
            label: caps.machineLabel,
            local: true,
            state: 'needs_update',
            message: 'Update Verde on this machine',
            last_ok_ms: null,
            sampled_at_ms: null,
            stale: false,
            pending: false,
            metrics: null,
          }],
        })
        setLastMachinesFetchMs(ts)
        return
      }
      const parsed = unwrapResult<HostMetrics>(response)
      if (!parsed || response.error || response.ok === false) {
        setMachines({
          generated_at_ms: ts,
          hosts: [{
            runtime_id: machineId,
            label: caps.machineLabel,
            local: true,
            state: 'unresponsive',
            message: rpcErrorMessage(response) || 'Could not read host metrics',
            last_ok_ms: cachedSingleMetricsOkMs,
            sampled_at_ms: cachedSingleMetrics?.sampled_at_ms ?? null,
            stale: Boolean(cachedSingleMetrics),
            pending: false,
            metrics: cachedSingleMetrics,
          }],
        })
        setMachinesError(rpcErrorMessage(response) || 'Could not read host metrics')
        setLastMachinesFetchMs(ts)
        return
      }
      cachedSingleMetrics = parsed
      cachedSingleMetricsOkMs = parsed.sampled_at_ms || ts
      setMachinesError(null)
      setMachines({
        generated_at_ms: ts,
        hosts: [{
          runtime_id: parsed.runtime_id || machineId,
          label: caps.machineLabel,
          local: true,
          state: 'ok',
          message: null,
          last_ok_ms: cachedSingleMetricsOkMs,
          sampled_at_ms: parsed.sampled_at_ms,
          stale: false,
          pending: false,
          metrics: parsed,
        }],
      })
      setLastMachinesFetchMs(ts)
      setLastUpdatedMs(ts)
    } catch (err) {
      if (gen !== machinesGen) return
      const msg = err instanceof Error ? err.message : 'Could not read host metrics'
      setMachinesError(msg)
      setMachines({
        generated_at_ms: ts,
        hosts: [{
          runtime_id: machineId,
          label: caps.machineLabel,
          local: true,
          state: 'offline',
          message: msg,
          last_ok_ms: cachedSingleMetricsOkMs,
          sampled_at_ms: cachedSingleMetrics?.sampled_at_ms ?? null,
          stale: Boolean(cachedSingleMetrics),
          pending: false,
          metrics: cachedSingleMetrics,
        }],
      })
    }
  }

  const loadSingleHostUsage = async (
    caps: InsightsCapabilities,
    parts: UsageParts,
    force: boolean,
    lGen: number | null,
    mGen: number | null,
    requestFilters: InsightsFilters,
  ): Promise<void> => {
    const requestTag = filterTagOf(requestFilters)
    const ts = now()
    const tasks: Promise<void>[] = []

    if (lGen !== null && (parts === 'limits' || parts === 'both')) {
      if (!caps.providersUsage) {
        if (lGen === limitsGen) {
          cachedSingleLimitsState = {
            state: 'needs_update',
            message: 'Update Verde on this machine',
            stale: false,
          }
          setLimitsError(null)
        }
      } else {
        tasks.push((async () => {
          try {
            const response = await callRpcAbortable('providers.usage', { refresh: force, wait_ms: PROVIDERS_WAIT_MS })
            if (!response || lGen !== limitsGen) return
            if (isInsufficientScopeRpc(response)) {
              cachedSingleLimitsState = {
                state: 'no_permission',
                message: "This pairing can't read machine status",
                stale: Boolean(cachedSingleLimits),
              }
              setLimitsError(null)
              return
            }
            if (isMethodUnavailableRpc(response)) {
              cachedSingleLimitsState = {
                state: 'needs_update',
                message: 'Update Verde on this machine',
                stale: false,
              }
              setLimitsError(null)
              return
            }
            const parsed = unwrapResult<ProvidersUsageResult>(response)
            if (!parsed || response.error || response.ok === false) {
              const msg = rpcErrorMessage(response) || 'Could not read plan limits'
              cachedSingleLimitsState = {
                state: 'unresponsive',
                message: msg,
                stale: Boolean(cachedSingleLimits),
              }
              setLimitsError(msg)
              return
            }
            cachedSingleLimits = parsed
            cachedSingleLimitsState = { state: 'ok', message: null, stale: false }
            setLimitsError(null)
            setLastLimitsFetchMs(now())
          } catch (err) {
            if (lGen !== limitsGen) return
            const msg = err instanceof Error ? err.message : 'Could not read plan limits'
            cachedSingleLimitsState = {
              state: 'offline',
              message: msg,
              stale: Boolean(cachedSingleLimits),
            }
            setLimitsError(msg)
          }
        })())
      }
    }

    if (mGen !== null && (parts === 'measured' || parts === 'both')) {
      if (!caps.usageSummary) {
        if (mGen === measuredGen) {
          cachedSingleMeasured = null
          cachedSingleMeasuredTag = null
          cachedSingleMeasuredState = {
            state: 'needs_update',
            message: 'Update Verde on this machine',
            stale: false,
          }
          setMeasuredFilterTag(requestTag)
          setMeasuredError(null)
        }
      } else {
        tasks.push((async () => {
          try {
            const response = await callRpcAbortable('usage.summary', {
              range: requestFilters.range,
              provider: requestFilters.provider || null,
              model: requestFilters.model || null,
              tz_offset_min: tzOffsetMin(),
            })
            if (!response || mGen !== measuredGen) return
            if (isInsufficientScopeRpc(response)) {
              cachedSingleMeasuredState = {
                state: 'no_permission',
                message: "This pairing can't read machine status",
                stale: sameMeasuredFilterTag(cachedSingleMeasuredTag, requestTag) && Boolean(cachedSingleMeasured),
              }
              setMeasuredError(null)
              return
            }
            if (isMethodUnavailableRpc(response)) {
              cachedSingleMeasured = null
              cachedSingleMeasuredTag = null
              cachedSingleMeasuredState = {
                state: 'needs_update',
                message: 'Update Verde on this machine',
                stale: false,
              }
              setMeasuredFilterTag(requestTag)
              setMeasuredError(null)
              return
            }
            const parsed = unwrapResult<UsageSummaryResult>(response)
            if (!parsed || response.error || response.ok === false) {
              const msg = rpcErrorMessage(response) || 'Could not read measured usage'
              const sameRange = sameMeasuredFilterTag(cachedSingleMeasuredTag, requestTag)
              if (!sameRange) {
                cachedSingleMeasured = null
                cachedSingleMeasuredTag = null
                setMeasuredFilterTag(null)
              }
              cachedSingleMeasuredState = {
                state: 'unresponsive',
                message: msg,
                stale: sameRange && Boolean(cachedSingleMeasured),
              }
              setMeasuredError(msg)
              return
            }
            cachedSingleMeasured = parsed
            cachedSingleMeasuredTag = requestTag
            cachedSingleMeasuredState = { state: 'ok', message: null, stale: false }
            setMeasuredFilterTag(requestTag)
            setMeasuredError(null)
          } catch (err) {
            if (mGen !== measuredGen) return
            const msg = err instanceof Error ? err.message : 'Could not read measured usage'
            const sameRange = sameMeasuredFilterTag(cachedSingleMeasuredTag, requestTag)
            if (!sameRange) {
              cachedSingleMeasured = null
              cachedSingleMeasuredTag = null
              setMeasuredFilterTag(null)
            }
            cachedSingleMeasuredState = {
              state: 'offline',
              message: msg,
              stale: sameRange && Boolean(cachedSingleMeasured),
            }
            setMeasuredError(msg)
          }
        })())
      }
    }

    await Promise.all(tasks)
    const stillValid =
      (lGen !== null && lGen === limitsGen) ||
      (mGen !== null && mGen === measuredGen)
    if (!stillValid) return
    setUsage(buildSingleHostUsageView(caps, filters()))
    setLastUpdatedMs(ts)
  }

  const loadMachines = async (force = false): Promise<void> => {
    const gen = ++machinesGen
    setMachinesLoading(true)
    try {
      const capRes = await ensureCapabilities(force && (!capabilities().loaded || mode() === 'legacy_single'))
      if (gen !== machinesGen) return

      if (capRes.failed && !capRes.caps.fleetOverview) {
        // Transient capability failure: surface error without locking into legacy_single.
        setMachinesError(capRes.errorMessage || 'Could not check machine capabilities')
        return
      }

      const caps = capRes.caps
      const useFleet = caps.fleetOverview && mode() !== 'paired_single' && mode() !== 'legacy_single'
      if (!useFleet) {
        if (mode() === 'unknown') setMode(caps.pairedHint ? 'paired_single' : 'legacy_single')
        await loadSingleHostMachines(caps, gen)
        return
      }

      // Owner fleet two-step paint: instant cached paint with wait_ms: 0 first.
      const first = await callRpcAbortable('machines.overview', { refresh: force, wait_ms: 0, hosts: [] })
      if (!first || gen !== machinesGen) return

      if (isForbiddenRpc(first)) {
        setMode('paired_single')
        await loadSingleHostMachines(caps, gen)
        return
      }
      if (isMethodUnavailableRpc(first)) {
        setMode('legacy_single')
        await loadSingleHostMachines(caps, gen)
        return
      }

      const firstResult = unwrapResult<MachinesOverviewResult>(first)
      if (!firstResult || first.error || first.ok === false) {
        setMachinesError(rpcErrorMessage(first) || 'Could not load machines')
        return
      }

      setMode('owner_fleet')
      setMachinesError(null)
      setMachines(firstResult)
      const ts1 = now()
      setLastMachinesFetchMs(ts1)
      setLastUpdatedMs(ts1)

      const hasPending = (firstResult.hosts ?? []).some((row) => row.pending)
      if ((hasPending || force) && isOpen() && gen === machinesGen) {
        const second = await callRpcAbortable('machines.overview', { refresh: false, wait_ms: FLEET_WAIT_MS, hosts: [] })
        if (!second || !isOpen() || gen !== machinesGen) return
        const secondResult = unwrapResult<MachinesOverviewResult>(second)
        if (secondResult && !second.error && second.ok !== false) {
          setMachines(secondResult)
          const ts2 = now()
          setLastMachinesFetchMs(ts2)
          setLastUpdatedMs(ts2)
        }
      }
    } catch (err) {
      if (gen !== machinesGen) return
      setMachinesError(err instanceof Error ? err.message : 'Could not load machines')
    } finally {
      if (gen === machinesGen) setMachinesLoading(false)
    }
  }

  const hostStatusKey = (h: UsageOverviewHostStatus) => h.runtime_id || h.profile_id || h.label

  const mergeHostStatuses = (
    previous: readonly UsageOverviewHostStatus[],
    incoming: readonly UsageOverviewHostStatus[],
    commitLimits: boolean,
    commitMeasured: boolean,
  ): UsageOverviewHostStatus[] => {
    if (commitLimits && commitMeasured) return [...incoming]
    const prevByKey = new Map(previous.map((h) => [hostStatusKey(h), h] as const))
    const seen = new Set<string>()
    const merged: UsageOverviewHostStatus[] = []

    for (const next of incoming) {
      const key = hostStatusKey(next)
      seen.add(key)
      const prev = prevByKey.get(key)
      if (!prev) {
        merged.push(next)
        continue
      }
      merged.push({
        ...prev,
        ...next,
        limits_state: commitLimits ? next.limits_state : prev.limits_state,
        limits_message: commitLimits ? next.limits_message : prev.limits_message,
        limits_pending: commitLimits ? next.limits_pending : prev.limits_pending,
        limits_stale: commitLimits ? next.limits_stale : prev.limits_stale,
        measured_state: commitMeasured ? next.measured_state : prev.measured_state,
        measured_message: commitMeasured ? next.measured_message : prev.measured_message,
        measured_pending: commitMeasured ? next.measured_pending : prev.measured_pending,
        measured_stale: commitMeasured ? next.measured_stale : prev.measured_stale,
        last_ok_ms: Math.max(prev.last_ok_ms ?? 0, next.last_ok_ms ?? 0) || null,
      })
    }
    for (const prev of previous) {
      if (!seen.has(hostStatusKey(prev))) merged.push(prev)
    }
    return merged
  }

  const mergeUsageByPart = (
    previous: UsageOverviewResult | null,
    incoming: UsageOverviewResult,
    commitLimits: boolean,
    commitMeasured: boolean,
  ): UsageOverviewResult => {
    if (!previous) {
      return {
        ...incoming,
        limits: commitLimits ? incoming.limits : [],
        measured: commitMeasured ? incoming.measured : emptyMeasuredOverview(incoming.hosts.length),
      }
    }
    if (commitLimits && commitMeasured) return incoming
    return {
      ...previous,
      generated_at_ms: incoming.generated_at_ms,
      restricted: incoming.restricted ?? previous.restricted,
      range: commitMeasured ? incoming.range : previous.range,
      hosts: mergeHostStatuses(previous.hosts, incoming.hosts, commitLimits, commitMeasured),
      limits: commitLimits ? incoming.limits : previous.limits,
      measured: commitMeasured ? incoming.measured : previous.measured,
    }
  }

  const loadUsage = async (parts: UsageParts = 'both', force = false): Promise<void> => {
    const wantsLimits = parts === 'limits' || parts === 'both'
    const wantsMeasured = parts === 'measured' || parts === 'both'
    const lGen = wantsLimits ? ++limitsGen : null
    const mGen = wantsMeasured ? ++measuredGen : null
    const requestFilters = filters()
    const requestTag = filterTagOf(requestFilters)

    if (wantsLimits) setLimitsLoading(true)
    if (wantsMeasured) setMeasuredLoading(true)

    const isLimitsCurrent = () => lGen !== null && lGen === limitsGen
    const isMeasuredCurrent = () => mGen !== null && mGen === measuredGen
    const anyCurrent = () => isLimitsCurrent() || isMeasuredCurrent()

    try {
      const capRes = await ensureCapabilities(force && (!capabilities().loaded || mode() === 'legacy_single'))
      if (!anyCurrent()) return

      if (capRes.failed && !capRes.caps.fleetOverview) {
        const msg = capRes.errorMessage || 'Could not check machine capabilities'
        if (isLimitsCurrent()) setLimitsError(msg)
        if (isMeasuredCurrent()) setMeasuredError(msg)
        return
      }

      const caps = capRes.caps
      const useFleet = caps.fleetOverview && mode() !== 'paired_single' && mode() !== 'legacy_single'
      if (!useFleet) {
        if (mode() === 'unknown') setMode(caps.pairedHint ? 'paired_single' : 'legacy_single')
        await loadSingleHostUsage(caps, parts, force, lGen, mGen, requestFilters)
        return
      }

      const baseParams = {
        hosts: requestFilters.machine ? [requestFilters.machine] : [],
        range: requestFilters.range,
        provider: requestFilters.provider || null,
        model: requestFilters.model || null,
        tz_offset_min: tzOffsetMin(),
        parts,
      }

      // Two-step paint: instant cached paint with wait_ms: 0 first.
      const first = await callRpcAbortable('usage.overview', { ...baseParams, refresh: force, wait_ms: 0 })
      if (!first || !anyCurrent()) return

      if (isForbiddenRpc(first)) {
        setMode('paired_single')
        await loadSingleHostUsage(caps, parts, force, lGen, mGen, requestFilters)
        return
      }
      if (isMethodUnavailableRpc(first)) {
        setMode('legacy_single')
        await loadSingleHostUsage(caps, parts, force, lGen, mGen, requestFilters)
        return
      }

      const firstResult = unwrapResult<UsageOverviewResult>(first)
      if (!firstResult || first.error || first.ok === false) {
        const msg = rpcErrorMessage(first) || 'Could not load usage'
        if (isLimitsCurrent()) setLimitsError(msg)
        if (isMeasuredCurrent()) setMeasuredError(msg)
        return
      }

      const commitL1 = isLimitsCurrent()
      const commitM1 = isMeasuredCurrent()
      setMode('owner_fleet')
      if (commitL1) setLimitsError(null)
      if (commitM1) {
        setMeasuredError(null)
        setMeasuredFilterTag(requestTag)
      }
      setUsage((prev) => mergeUsageByPart(prev, firstResult, commitL1, commitM1))
      const ts1 = now()
      if (commitL1) setLastLimitsFetchMs(ts1)
      setLastUpdatedMs(ts1)

      const hasPending = (firstResult.hosts ?? []).some((row) =>
        (commitL1 && row.limits_pending) || (commitM1 && row.measured_pending),
      )
      if ((hasPending || force) && isOpen() && anyCurrent()) {
        const secondParts: UsageParts =
          isLimitsCurrent() && isMeasuredCurrent()
            ? 'both'
            : isLimitsCurrent()
              ? 'limits'
              : 'measured'
        const second = await callRpcAbortable('usage.overview', {
          ...baseParams,
          parts: secondParts,
          refresh: false,
          wait_ms: FLEET_WAIT_MS,
        })
        if (!second || !isOpen() || !anyCurrent()) return
        const secondResult = unwrapResult<UsageOverviewResult>(second)
        if (secondResult && !second.error && second.ok !== false) {
          const commitL2 = isLimitsCurrent() && (secondParts === 'limits' || secondParts === 'both')
          const commitM2 = isMeasuredCurrent() && (secondParts === 'measured' || secondParts === 'both')
          if (commitL2 || commitM2) {
            setUsage((prev) => mergeUsageByPart(prev, secondResult, commitL2, commitM2))
            if (commitM2) setMeasuredFilterTag(requestTag)
            const ts2 = now()
            if (commitL2) setLastLimitsFetchMs(ts2)
            setLastUpdatedMs(ts2)
          }
        }
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'Could not load usage'
      if (isLimitsCurrent()) setLimitsError(msg)
      if (isMeasuredCurrent()) setMeasuredError(msg)
    } finally {
      if (isLimitsCurrent()) setLimitsLoading(false)
      if (isMeasuredCurrent()) setMeasuredLoading(false)
    }
  }

  const refreshAll = async (force = true): Promise<void> => {
    setRefreshing(true)
    setNowMs(now())
    try {
      if (force && (!capabilities().loaded || mode() === 'legacy_single')) {
        await ensureCapabilities(true)
      }
      await Promise.all([loadMachines(force), loadUsage('both', force)])
    } finally {
      setRefreshing(false)
    }
  }

  const open = (section?: InsightsSectionTab) => {
    deps.onOpen?.()
    batch(() => {
      if (section) setSectionTab(section)
      setIsOpen(true)
      setNowMs(now())
    })
    docFocused = isDocVisible()
    syncPolling()
    void Promise.all([loadMachines(false), loadUsage('both', false)])
  }

  const close = () => {
    // Invalidate all in-flight generations and abort any delayed wait_ms: 8000 reads.
    machinesGen += 1
    limitsGen += 1
    measuredGen += 1
    abortInFlight()
    clearTimers()
    batch(() => {
      setSelectedMachineKey(null)
      setIsOpen(false)
      setMachinesLoading(false)
      setLimitsLoading(false)
      setMeasuredLoading(false)
      setRefreshing(false)
    })
  }

  const updateFilters = (patch: Partial<InsightsFilters>) => {
    const prev = filters()
    const nextProvider = patch.provider !== undefined ? patch.provider : prev.provider
    const nextModel =
      patch.provider !== undefined && patch.provider !== prev.provider && patch.model === undefined
        ? ''
        : patch.model !== undefined
          ? patch.model
          : prev.model
    const next: InsightsFilters = {
      machine: patch.machine !== undefined ? patch.machine : prev.machine,
      provider: nextProvider,
      model: nextProvider ? nextModel : '',
      range: patch.range !== undefined ? patch.range : prev.range,
      view: patch.view !== undefined ? patch.view : prev.view,
    }
    setFiltersSignal(next)
    saveInsightsFilters(next, deps.storage)

    const affectsLimits = next.machine !== prev.machine || next.provider !== prev.provider
    const affectsMeasured =
      next.machine !== prev.machine ||
      next.provider !== prev.provider ||
      next.model !== prev.model ||
      next.range !== prev.range

    if (affectsMeasured) {
      // Never leave previous range/filter measured totals displayed under the new filter.
      setMeasuredFilterTag(null)
      setMeasuredError(null)
      cachedSingleMeasured = null
      cachedSingleMeasuredTag = null
      setUsage((current) =>
        current
          ? {
              ...current,
              range: next.range,
              measured: emptyMeasuredOverview(current.hosts.length),
            }
          : current,
      )
    }

    if (!isOpen()) return
    if (affectsLimits && affectsMeasured) {
      void loadUsage('both', false)
    } else if (affectsMeasured) {
      void loadUsage('measured', false)
    } else if (affectsLimits) {
      void loadUsage('limits', false)
    }
  }

  const setDocumentActive = (active: boolean) => {
    const wasActive = docFocused
    docFocused = active
    syncPolling()
    if (active && !wasActive && isOpen()) {
      const ts = now()
      setNowMs(ts)
      const lastM = lastMachinesFetchMs()
      if (lastM === null || ts - lastM >= METRICS_POLL_MS) {
        void loadMachines(false)
      }
      const lastL = lastLimitsFetchMs()
      if (lastL === null || ts - lastL >= LIMITS_POLL_MS) {
        void loadUsage('limits', false)
      }
    }
  }

  const bindWindowEvents = () => {
    if (typeof window === 'undefined' || typeof document === 'undefined') return () => {}
    const update = () => {
      const visible = document.visibilityState !== 'hidden'
      const focused = typeof document.hasFocus === 'function' ? document.hasFocus() : true
      setDocumentActive(visible && focused)
    }
    const onBlur = () => setDocumentActive(false)
    const onFocus = () => setDocumentActive(document.visibilityState !== 'hidden')
    document.addEventListener('visibilitychange', update)
    window.addEventListener('blur', onBlur)
    window.addEventListener('focus', onFocus)
    return () => {
      document.removeEventListener('visibilitychange', update)
      window.removeEventListener('blur', onBlur)
      window.removeEventListener('focus', onFocus)
    }
  }

  return {
    // State accessors
    isOpen,
    sectionTab,
    setSectionTab,
    selectedMachineKey,
    setSelectedMachineKey,
    filters,
    capabilities,
    mode,
    singleHostCaption,
    machines,
    usage,
    measuredFilterTag,
    measuredReady,
    machinesLoading,
    limitsLoading,
    measuredLoading,
    usageLoading,
    refreshing,
    machinesError,
    limitsError,
    measuredError,
    usageError,
    nowMs,
    lastUpdatedMs,
    pollingActive,
    // Actions
    open,
    close,
    updateFilters,
    refreshAll,
    loadMachines,
    loadUsage,
    ensureCapabilities,
    setDocumentActive,
    bindWindowEvents,
  }
}

export type InsightsController = ReturnType<typeof createInsightsController>

/// Shared app-level Insights controller.
export const insights = createInsightsController()
