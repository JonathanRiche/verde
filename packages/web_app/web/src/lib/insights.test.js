import { describe, expect, test } from 'bun:test'

import { INSIGHTS_COMMANDS } from './commands.ts'
import {
  CAP_FLEET_OVERVIEW,
  CAP_HOST_METRICS,
  CAP_PROVIDERS_USAGE,
  CAP_USAGE_SUMMARY,
  COUNTDOWN_TICK_MS,
  DEFAULT_INSIGHTS_FILTERS,
  FLEET_WAIT_MS,
  INSIGHTS_FILTERS_STORAGE_KEY,
  LIMITS_POLL_MS,
  METRICS_POLL_MS,
  buildSingleHostLimits,
  buildSingleHostMeasured,
  computeWindowPresentation,
  createInsightsController,
  groupResetsAgenda,
  hostStateText,
  loadInsightsFilters,
  meterTone,
  saveInsightsFilters,
  splitCostAmounts,
  sumUsageTotals,
} from './insights.ts'

function createFakeTimers() {
  let nextId = 1
  const timers = new Map()
  return {
    timers,
    setIntervalFn(fn, ms) {
      const id = nextId++
      timers.set(id, { fn, ms })
      return id
    },
    clearIntervalFn(id) {
      timers.delete(id)
    },
    fireByMs(ms) {
      for (const entry of [...timers.values()]) {
        if (entry.ms === ms) entry.fn()
      }
    },
  }
}

function createMemoryStorage(initial = {}) {
  const map = new Map(Object.entries(initial))
  return {
    map,
    getItem(key) {
      return map.has(key) ? map.get(key) : null
    },
    setItem(key, value) {
      map.set(key, String(value))
    },
  }
}

const flush = () => new Promise((resolve) => setTimeout(resolve, 0))

describe('insights owner fleet mode', () => {
  test('uses two-step paint (wait_ms: 0 then wait_ms: 8000 when pending) and never shows single-host caption', async () => {
    const calls = []
    let nowVal = 1_700_000_000_000
    const timers = createFakeTimers()

    const rpc = async (method, params) => {
      calls.push({ method, params })
      if (method === 'core.capabilities') {
        return {
          result: {
            runtime_id: 'rt-local',
            server_version: '0.9.0',
            runtime_capabilities: [
              CAP_FLEET_OVERVIEW,
              CAP_HOST_METRICS,
              CAP_USAGE_SUMMARY,
              CAP_PROVIDERS_USAGE,
            ],
          },
        }
      }
      if (method === 'machines.overview') {
        if (params.wait_ms === 0) {
          return {
            result: {
              generated_at_ms: nowVal,
              hosts: [
                {
                  runtime_id: 'rt-local',
                  label: 'workstation',
                  local: true,
                  state: 'ok',
                  pending: false,
                  sampled_at_ms: nowVal - 1000,
                  metrics: {
                    runtime_id: 'rt-local',
                    sampled_at_ms: nowVal - 1000,
                    os: 'linux',
                    arch: 'x86_64',
                    cpu: { used_percent: 23, cores: 16 },
                    memory: { used_bytes: 12e9, total_bytes: 24e9, available_bytes: 12e9 },
                    disks: [{ id: 'home', label: 'Home', available_bytes: 50e9, total_bytes: 500e9 }],
                    agents: { working: 2, waiting: 1, queued: 0, terminal_known: true },
                  },
                },
                {
                  runtime_id: 'rt-studio',
                  label: 'studio',
                  local: false,
                  state: 'connecting',
                  pending: true,
                },
              ],
            },
          }
        }
        return {
          result: {
            generated_at_ms: nowVal + 500,
            hosts: [
              {
                runtime_id: 'rt-local',
                label: 'workstation',
                local: true,
                state: 'ok',
                pending: false,
                sampled_at_ms: nowVal,
              },
              {
                runtime_id: 'rt-studio',
                label: 'studio',
                local: false,
                state: 'ok',
                pending: false,
                sampled_at_ms: nowVal + 500,
              },
            ],
          },
        }
      }
      if (method === 'usage.overview') {
        if (params.wait_ms === 0) {
          return {
            result: {
              generated_at_ms: nowVal,
              range: params.range,
              hosts: [
                {
                  runtime_id: 'rt-local',
                  label: 'workstation',
                  local: true,
                  limits_state: 'ok',
                  limits_pending: false,
                  measured_state: 'ok',
                  measured_pending: false,
                },
                {
                  runtime_id: 'rt-studio',
                  label: 'studio',
                  local: false,
                  limits_state: 'connecting',
                  limits_pending: true,
                  measured_state: 'ok',
                  measured_pending: false,
                },
              ],
              limits: [],
              measured: {
                since_ms: nowVal - 86_400_000,
                to_ms: nowVal,
                hosts_reporting: 1,
                hosts_total: 2,
                totals: { turns: 0, turns_measured: 0, turns_partial: 0, turns_with_cost: 0, input: 0, output: 0, cache_read: 0, cache_write: 0, reasoning: 0, cost: [] },
                by_provider: [],
                by_model: [],
                by_machine: [],
                series: [],
              },
            },
          }
        }
        return {
          result: {
            generated_at_ms: nowVal + 500,
            range: params.range,
            hosts: [
              {
                runtime_id: 'rt-local',
                label: 'workstation',
                local: true,
                limits_state: 'ok',
                limits_pending: false,
                measured_state: 'ok',
                measured_pending: false,
              },
              {
                runtime_id: 'rt-studio',
                label: 'studio',
                local: false,
                limits_state: 'ok',
                limits_pending: false,
                measured_state: 'ok',
                measured_pending: false,
              },
            ],
            limits: [
              {
                account_id: 'codex-1',
                provider: 'codex',
                label: 'Codex',
                status: 'ok',
                plan: 'Plus',
                windows: [{ id: 'primary', label: '5-hour', used_percent: 28, resets_at_ms: nowVal + 3_600_000, window_minutes: 300 }],
                fetched_at_ms: nowVal + 500,
                stale: false,
                shared_uncertain: false,
                machines: ['rt-local', 'rt-studio'],
                machine_labels: ['workstation', 'studio'],
              },
            ],
            measured: {
              since_ms: nowVal - 86_400_000,
              to_ms: nowVal + 500,
              hosts_reporting: 2,
              hosts_total: 2,
              totals: { turns: 4, turns_measured: 4, turns_partial: 0, turns_with_cost: 0, input: 1000, output: 500, cache_read: 0, cache_write: 0, reasoning: 0, cost: [] },
              by_provider: [],
              by_model: [],
              by_machine: [],
              series: [],
            },
          },
        }
      }
      throw new Error(`unexpected method ${method}`)
    }

    const ctrl = createInsightsController({
      rpc,
      now: () => nowVal,
      tzOffsetMin: () => -300,
      storage: createMemoryStorage(),
      hostname: () => 'workstation.local',
      isDocumentVisible: () => true,
      setIntervalFn: timers.setIntervalFn,
      clearIntervalFn: timers.clearIntervalFn,
    })

    ctrl.open('machines')
    await flush()
    await flush()

    expect(ctrl.mode()).toBe('owner_fleet')
    expect(ctrl.singleHostCaption()).toBeNull()

    const machineCalls = calls.filter((c) => c.method === 'machines.overview')
    expect(machineCalls.map((c) => c.params.wait_ms)).toEqual([0, FLEET_WAIT_MS])

    const usageCalls = calls.filter((c) => c.method === 'usage.overview')
    expect(usageCalls.map((c) => c.params.wait_ms)).toEqual([0, FLEET_WAIT_MS])
    expect(ctrl.machines()?.hosts.find((h) => h.label === 'studio')?.state).toBe('ok')
    expect(ctrl.usage()?.limits.length).toBe(1)

    ctrl.close()
  })
})

describe('insights paired browser session mode', () => {
  test('falls back to per-host RPCs on forbidden fleet call and displays honest single-host caption', async () => {
    const calls = []
    const nowVal = 1_700_000_000_000
    const timers = createFakeTimers()

    const rpc = async (method, params) => {
      calls.push({ method, params })
      if (method === 'core.capabilities') {
        return {
          result: {
            runtime_id: 'rt-mac-mini',
            server_version: '0.9.0',
            host_label: 'Mac mini',
            runtime_capabilities: [
              CAP_FLEET_OVERVIEW,
              CAP_HOST_METRICS,
              CAP_USAGE_SUMMARY,
              CAP_PROVIDERS_USAGE,
            ],
          },
        }
      }
      if (method === 'machines.overview' || method === 'usage.overview') {
        return { ok: false, error: { code: 'forbidden', message: 'method is not available to paired sessions' } }
      }
      if (method === 'host.metrics') {
        return {
          result: {
            runtime_id: 'rt-mac-mini',
            sampled_at_ms: nowVal,
            os: 'macos',
            arch: 'aarch64',
            server_version: '0.9.0',
            cpu: { used_percent: 12, cores: 10 },
            memory: { used_bytes: 8e9, total_bytes: 32e9, available_bytes: 24e9 },
            disks: [{ id: 'home', label: 'Home', available_bytes: 200e9, total_bytes: 500e9 }],
            agents: { working: 1, waiting: 0, queued: 0, terminal_known: false },
          },
        }
      }
      if (method === 'providers.usage') {
        return {
          result: {
            runtime_id: 'rt-mac-mini',
            generated_at_ms: nowVal,
            providers: [
              {
                provider: 'claude',
                label: 'Claude',
                status: 'ok',
                plan: 'Max',
                fetched_at_ms: nowVal,
                windows: [{ id: 'five_hour', label: '5-hour', used_percent: 40, resets_at_ms: nowVal + 7_200_000, window_minutes: 300 }],
              },
            ],
          },
        }
      }
      if (method === 'usage.summary') {
        return {
          result: {
            runtime_id: 'rt-mac-mini',
            generated_at_ms: nowVal,
            since_ms: nowVal - 86_400_000,
            to_ms: nowVal,
            totals: {
              turns: 5,
              turns_measured: 4,
              turns_partial: 1,
              turns_with_cost: 3,
              input: 20_000,
              output: 5_000,
              cache_read: 10_000,
              cache_write: 1_000,
              reasoning: 500,
              cost: [{ basis: 'estimated', currency: 'USD', micros: 420_000 }],
            },
            models: [
              {
                provider: 'claude',
                model: 'claude-sonnet-4',
                totals: {
                  turns: 5,
                  turns_measured: 4,
                  turns_partial: 1,
                  turns_with_cost: 3,
                  input: 20_000,
                  output: 5_000,
                  cache_read: 10_000,
                  cache_write: 1_000,
                  reasoning: 500,
                  cost: [{ basis: 'estimated', currency: 'USD', micros: 420_000 }],
                },
              },
            ],
            series: [{ start_ms: nowVal - 3_600_000, provider: 'claude', tokens: 36_000, cost_estimated_micros: 420_000, cost_reported_micros: 0 }],
          },
        }
      }
      throw new Error(`unexpected method ${method}`)
    }

    const ctrl = createInsightsController({
      rpc,
      now: () => nowVal,
      storage: createMemoryStorage(),
      isDocumentVisible: () => true,
      setIntervalFn: timers.setIntervalFn,
      clearIntervalFn: timers.clearIntervalFn,
    })

    ctrl.open('machines')
    await flush()
    await flush()

    expect(ctrl.mode()).toBe('paired_single')
    expect(ctrl.singleHostCaption()).toBe('This browser sees only Mac mini')
    expect(ctrl.machines()?.hosts).toHaveLength(1)
    expect(ctrl.machines()?.hosts[0].state).toBe('ok')
    expect(ctrl.machines()?.hosts[0].metrics?.agents?.terminal_known).toBe(false)
    expect(ctrl.usage()?.limits).toHaveLength(1)
    expect(ctrl.usage()?.limits[0].label).toBe('Claude')
    expect(ctrl.usage()?.measured.totals.turns_measured).toBe(4)

    // Subsequent poll uses host.metrics directly without touching machines.overview again.
    const fleetCallsBefore = calls.filter((c) => c.method === 'machines.overview').length
    timers.fireByMs(METRICS_POLL_MS)
    await flush()
    const fleetCallsAfter = calls.filter((c) => c.method === 'machines.overview').length
    expect(fleetCallsAfter).toBe(fleetCallsBefore)
    expect(calls.filter((c) => c.method === 'host.metrics').length).toBe(2)

    ctrl.close()
  })
})

describe('insights old daemon fallback (limits only)', () => {
  test('renders plan limits when only providers.usage.v1 exists and marks metrics/measured needs_update without calling them', async () => {
    const calls = []
    const nowVal = 1_700_000_000_000
    const timers = createFakeTimers()

    const rpc = async (method, params) => {
      calls.push({ method, params })
      if (method === 'core.capabilities') {
        return {
          result: {
            runtime_id: 'rt-old',
            server_version: '0.7.1',
            runtime_capabilities: [CAP_PROVIDERS_USAGE],
          },
        }
      }
      if (method === 'providers.usage') {
        return {
          result: {
            runtime_id: 'rt-old',
            generated_at_ms: nowVal,
            providers: [
              {
                provider: 'codex',
                label: 'Codex',
                status: 'ok',
                plan: 'Plus',
                fetched_at_ms: nowVal,
                windows: [{ id: 'primary', label: '5-hour', used_percent: 15, resets_at_ms: nowVal + 10_000_000, window_minutes: 300 }],
              },
            ],
          },
        }
      }
      throw new Error(`should not call unsupported method: ${method}`)
    }

    const ctrl = createInsightsController({
      rpc,
      now: () => nowVal,
      storage: createMemoryStorage(),
      hostname: () => 'legacy-box.tailnet.ts.net',
      isDocumentVisible: () => true,
      setIntervalFn: timers.setIntervalFn,
      clearIntervalFn: timers.clearIntervalFn,
    })

    ctrl.open('usage')
    await flush()
    await flush()

    expect(ctrl.mode()).toBe('legacy_single')
    expect(ctrl.singleHostCaption()).toBe('This browser sees only legacy-box')
    expect(calls.map((c) => c.method)).toEqual(['core.capabilities', 'providers.usage'])

    // Metrics and measured are marked needs_update with honest copy.
    expect(ctrl.machines()?.hosts[0].state).toBe('needs_update')
    expect(ctrl.machines()?.hosts[0].message).toBe('Update Verde on this machine')
    expect(ctrl.usage()?.hosts[0].measured_state).toBe('needs_update')
    expect(ctrl.usage()?.hosts[0].measured_message).toBe('Update Verde on this machine')

    // Plan limits still render cleanly!
    expect(ctrl.usage()?.hosts[0].limits_state).toBe('ok')
    expect(ctrl.usage()?.limits).toHaveLength(1)
    expect(ctrl.usage()?.limits[0].provider).toBe('codex')
    expect(ctrl.usage()?.limits[0].windows[0].pace).toBeTruthy()

    ctrl.close()
  })
})

describe('partial offline / stale hosts and honest state text', () => {
  test('hostStateText renders honest copy for every HostState', () => {
    const now = 1_700_000_000_000
    expect(hostStateText('ok')).toBe('')
    expect(hostStateText('connecting')).toBe('Connecting…')
    expect(hostStateText('offline', { lastOkMs: now - 2 * 3_600_000, nowMs: now })).toBe('Offline · last seen 2h ago')
    expect(hostStateText('offline')).toBe('Offline')
    expect(hostStateText('unresponsive', { sampledAtMs: now - 600_000, nowMs: now })).toContain('Not answering · values from ')
    expect(hostStateText('access_revoked')).toBe('Access removed. Pair again')
    expect(hostStateText('identity_changed')).toBe("This isn't the machine you paired. Review")
    expect(hostStateText('no_permission')).toBe("This pairing can't read machine status")
    expect(hostStateText('needs_update')).toBe('Update Verde on this machine')
    expect(hostStateText('needs_app')).toBe('Connects from the desktop app')
  })

  test('single-host metrics keeps last good values as stale when a later read fails', async () => {
    let nowVal = 1_700_000_000_000
    let failMetrics = false
    const timers = createFakeTimers()

    const rpc = async (method) => {
      if (method === 'core.capabilities') {
        return { result: { runtime_id: 'rt-1', runtime_capabilities: [CAP_HOST_METRICS] } }
      }
      if (method === 'host.metrics') {
        if (failMetrics) return { ok: false, error: { code: 'timeout', message: 'deadline exceeded' } }
        return {
          result: {
            runtime_id: 'rt-1',
            sampled_at_ms: nowVal,
            os: 'linux',
            arch: 'x86_64',
            cpu: { used_percent: 44, cores: 8 },
            agents: { working: 1, waiting: 0, queued: 0, terminal_known: true },
          },
        }
      }
      return { result: {} }
    }

    const ctrl = createInsightsController({
      rpc,
      now: () => nowVal,
      storage: createMemoryStorage(),
      isDocumentVisible: () => true,
      setIntervalFn: timers.setIntervalFn,
      clearIntervalFn: timers.clearIntervalFn,
    })

    ctrl.open('machines')
    await flush()
    await flush()
    expect(ctrl.machines()?.hosts[0].state).toBe('ok')
    expect(ctrl.machines()?.hosts[0].metrics?.cpu?.used_percent).toBe(44)

    failMetrics = true
    nowVal += 15_000
    await ctrl.loadMachines(false)
    expect(ctrl.machines()?.hosts[0].state).toBe('unresponsive')
    expect(ctrl.machines()?.hosts[0].stale).toBe(true)
    expect(ctrl.machines()?.hosts[0].metrics?.cpu?.used_percent).toBe(44)

    ctrl.close()
  })
})

describe('separate reported vs estimated costs (never summed)', () => {
  test('splitCostAmounts, sumUsageTotals, and buildSingleHostMeasured keep bases and currencies separate', () => {
    const totals = sumUsageTotals([
      {
        turns: 3,
        turns_measured: 3,
        turns_partial: 0,
        turns_with_cost: 3,
        input: 1000,
        output: 200,
        cache_read: 0,
        cache_write: 0,
        reasoning: 0,
        cost: [
          { basis: 'estimated', currency: 'USD', micros: 1_500_000 },
          { basis: 'reported', currency: 'USD', micros: 2_000_000 },
        ],
      },
      {
        turns: 2,
        turns_measured: 2,
        turns_partial: 0,
        turns_with_cost: 2,
        input: 500,
        output: 100,
        cache_read: 0,
        cache_write: 0,
        reasoning: 0,
        cost: [
          { basis: 'estimated', currency: 'USD', micros: 500_000 },
          { basis: 'reported', currency: 'EUR', micros: 750_000 },
        ],
      },
    ])

    const split = splitCostAmounts(totals.cost)
    expect(split.estimated).toEqual([{ basis: 'estimated', currency: 'USD', micros: 2_000_000 }])
    expect(split.reported).toEqual([
      { basis: 'reported', currency: 'EUR', micros: 750_000 },
      { basis: 'reported', currency: 'USD', micros: 2_000_000 },
    ])

    const summary = buildSingleHostMeasured(
      {
        runtime_id: 'rt-1',
        generated_at_ms: 1000,
        since_ms: 500,
        to_ms: 1000,
        totals,
        models: [
          { provider: 'claude', model: 'sonnet', totals },
          {
            provider: 'codex',
            model: 'gpt-5',
            totals: {
              turns: 4,
              turns_measured: 4,
              turns_partial: 0,
              turns_with_cost: 0,
              input: 8000,
              output: 1000,
              cache_read: 0,
              cache_write: 0,
              reasoning: 0,
              cost: [],
            },
          },
        ],
        series: [],
      },
      'rt-1',
      'this machine',
    )
    expect(summary.by_provider.find((p) => p.provider === 'codex')?.totals.turns_with_cost).toBe(0)
    expect(splitCostAmounts(summary.by_provider.find((p) => p.provider === 'claude')?.totals.cost).estimated[0].micros).toBe(2_000_000)
    expect(splitCostAmounts(summary.by_provider.find((p) => p.provider === 'claude')?.totals.cost).reported).toHaveLength(2)
  })
})

describe('pace, thresholds, and resets agenda', () => {
  test('computeWindowPresentation covers on_pace, ahead, under, just_started, reset_due, and >7d no-pace', () => {
    const now = 1_700_000_000_000
    const w5h = 300
    const w5hMs = w5h * 60_000

    const onPace = computeWindowPresentation(
      { id: 'w1', label: '5-hour', used_percent: 52, resets_at_ms: now + w5hMs / 2, window_minutes: w5h },
      now,
    )
    expect(onPace.leftPercent).toBe(48)
    expect(onPace.evenLeftPercent).toBe(50)
    expect(onPace.pace).toBe('on_pace')
    expect(onPace.paceText).toBe('On pace')

    const ahead = computeWindowPresentation(
      { id: 'w2', label: '5-hour', used_percent: 80, resets_at_ms: now + w5hMs / 2, window_minutes: w5h },
      now,
    )
    expect(ahead.leftPercent).toBe(20)
    expect(ahead.severity).toBe('warning')
    expect(ahead.pace).toBe('ahead')
    expect(ahead.paceText).toContain('Ahead of pace')
    expect(ahead.paceText).toContain('At this rate, runs out around')

    const under = computeWindowPresentation(
      { id: 'w3', label: '5-hour', used_percent: 20, resets_at_ms: now + w5hMs / 2, window_minutes: w5h },
      now,
    )
    expect(under.pace).toBe('under')
    expect(under.paceText).toContain('Under pace')

    const started = computeWindowPresentation(
      { id: 'w4', label: '5-hour', used_percent: 5, resets_at_ms: now + w5hMs - w5hMs / 100, window_minutes: w5h },
      now,
    )
    expect(started.pace).toBe('just_started')
    expect(started.paceText).toBe('Window just started')

    const due = computeWindowPresentation(
      { id: 'w5', label: '5-hour', used_percent: 95, resets_at_ms: now - 1000, window_minutes: w5h },
      now,
    )
    expect(due.resetDue).toBe(true)
    expect(due.pace).toBe('reset_due')
    expect(due.paceText).toBe('Reset due · refresh')

    const monthly = computeWindowPresentation(
      { id: 'w6', label: 'Monthly', used_percent: 40, resets_at_ms: now + 10 * 86_400_000, window_minutes: 30 * 24 * 60 },
      now,
    )
    expect(monthly.leftPercent).toBe(60)
    expect(monthly.pace).toBeNull()
    expect(monthly.paceText).toBeNull()
  })

  test('meterTone triggers critical only past thresholds (CPU/RAM >= 90%, Disk <= 10% free)', () => {
    expect(meterTone('cpu', 89.9)).toBe('normal')
    expect(meterTone('cpu', 90)).toBe('critical')
    expect(meterTone('memory', 89)).toBe('normal')
    expect(meterTone('memory', 92)).toBe('critical')
    expect(meterTone('disk', 11)).toBe('normal')
    expect(meterTone('disk', 10)).toBe('critical')
    expect(meterTone('disk', 5)).toBe('critical')
  })

  test('groupResetsAgenda sorts chronologically into Today, Tomorrow, This week, and Later', () => {
    const base = new Date(2026, 5, 10, 10, 0, 0).getTime()
    const limits = buildSingleHostLimits(
      {
        runtime_id: 'rt-1',
        generated_at_ms: base,
        providers: [
          {
            provider: 'codex',
            label: 'Codex',
            status: 'ok',
            windows: [
              { id: 'w-later', label: 'Monthly', used_percent: 10, resets_at_ms: base + 12 * 86_400_000 },
              { id: 'w-today', label: '5-hour', used_percent: 30, resets_at_ms: base + 3 * 3_600_000 },
              { id: 'w-week', label: 'Weekly', used_percent: 60, resets_at_ms: base + 4 * 86_400_000 },
              { id: 'w-tomorrow', label: 'Daily', used_percent: 50, resets_at_ms: base + 24 * 3_600_000 },
            ],
          },
        ],
      },
      'rt-1',
      'this machine',
      base,
    )
    const { items, groups } = groupResetsAgenda(limits, base)
    expect(items.map((i) => i.windowId)).toEqual(['w-today', 'w-tomorrow', 'w-week', 'w-later'])
    expect(groups.map((g) => g.bucket)).toEqual(['Today', 'Tomorrow', 'This week', 'Later'])
  })
})

describe('filter persistence and storage safety', () => {
  test('saves and restores filters, resets model when provider changes, and handles broken storage safely', () => {
    const storage = createMemoryStorage()
    saveInsightsFilters(
      { machine: 'rt-2', provider: 'claude', model: 'claude-sonnet-4', range: '30d', view: 'cost' },
      storage,
    )
    expect(loadInsightsFilters(storage)).toEqual({
      machine: 'rt-2',
      provider: 'claude',
      model: 'claude-sonnet-4',
      range: '30d',
      view: 'cost',
    })

    // Corrupt storage falls back cleanly.
    const corrupt = createMemoryStorage({ [INSIGHTS_FILTERS_STORAGE_KEY]: '{not-json' })
    expect(loadInsightsFilters(corrupt)).toEqual(DEFAULT_INSIGHTS_FILTERS)

    // Throwing storage never crashes.
    const throwing = {
      getItem() {
        throw new Error('SecurityError')
      },
      setItem() {
        throw new Error('QuotaExceededError')
      },
    }
    expect(loadInsightsFilters(throwing)).toEqual(DEFAULT_INSIGHTS_FILTERS)
    expect(() => saveInsightsFilters(DEFAULT_INSIGHTS_FILTERS, throwing)).not.toThrow()

    // Controller resets model when provider changes.
    const ctrl = createInsightsController({
      rpc: async () => ({ result: { runtime_capabilities: [] } }),
      storage,
      isDocumentVisible: () => false,
    })
    expect(ctrl.filters().model).toBe('claude-sonnet-4')
    ctrl.updateFilters({ provider: 'codex' })
    expect(ctrl.filters().provider).toBe('codex')
    expect(ctrl.filters().model).toBe('')
    expect(loadInsightsFilters(storage).provider).toBe('codex')
  })
})

describe('polling lifecycle and zero polling when hidden', () => {
  test('does not poll when closed or hidden, ticks locally every 30s without RPC, and polls metrics/limits only while visible', async () => {
    const calls = []
    let nowVal = 1_700_000_000_000
    let visible = false
    const timers = createFakeTimers()

    const rpc = async (method, params) => {
      calls.push({ method, params })
      if (method === 'core.capabilities') {
        return {
          result: {
            runtime_id: 'rt-1',
            runtime_capabilities: [CAP_FLEET_OVERVIEW, CAP_HOST_METRICS, CAP_USAGE_SUMMARY, CAP_PROVIDERS_USAGE],
          },
        }
      }
      if (method === 'machines.overview') {
        return { result: { generated_at_ms: nowVal, hosts: [{ runtime_id: 'rt-1', label: 'local', local: true, state: 'ok', pending: false }] } }
      }
      if (method === 'usage.overview') {
        return {
          result: {
            generated_at_ms: nowVal,
            range: params.range,
            hosts: [{ runtime_id: 'rt-1', label: 'local', local: true, limits_state: 'ok', measured_state: 'ok' }],
            limits: [],
            measured: {
              since_ms: nowVal,
              to_ms: nowVal,
              hosts_reporting: 1,
              hosts_total: 1,
              totals: { turns: 0, turns_measured: 0, turns_partial: 0, turns_with_cost: 0, input: 0, output: 0, cache_read: 0, cache_write: 0, reasoning: 0, cost: [] },
              by_provider: [],
              by_model: [],
              by_machine: [],
              series: [],
            },
          },
        }
      }
      return { result: {} }
    }

    const ctrl = createInsightsController({
      rpc,
      now: () => nowVal,
      storage: createMemoryStorage(),
      isDocumentVisible: () => visible,
      setIntervalFn: timers.setIntervalFn,
      clearIntervalFn: timers.clearIntervalFn,
    })

    // Closed -> zero timers.
    expect(ctrl.pollingActive()).toBe(false)
    expect(timers.timers.size).toBe(0)

    // Opened while hidden -> still zero timers!
    ctrl.open('machines')
    await flush()
    expect(ctrl.pollingActive()).toBe(false)
    expect(timers.timers.size).toBe(0)

    // Becomes visible & focused -> starts 10s metrics, 5m limits, 30s local tick.
    visible = true
    ctrl.setDocumentActive(true)
    expect(ctrl.pollingActive()).toBe(true)
    const intervals = [...timers.timers.values()].map((t) => t.ms).sort((a, b) => a - b)
    expect(intervals).toEqual([METRICS_POLL_MS, COUNTDOWN_TICK_MS, LIMITS_POLL_MS])

    // Local 30s tick updates nowMs with ZERO RPC calls.
    const countBeforeTick = calls.length
    nowVal += COUNTDOWN_TICK_MS
    timers.fireByMs(COUNTDOWN_TICK_MS)
    expect(ctrl.nowMs()).toBe(nowVal)
    expect(calls.length).toBe(countBeforeTick)

    // Metrics 10s tick calls machines.overview only (never usage.overview).
    timers.fireByMs(METRICS_POLL_MS)
    await flush()
    expect(calls[calls.length - 1].method).toBe('machines.overview')

    // Limits 5m tick calls usage.overview with parts: 'limits' (never measured).
    timers.fireByMs(LIMITS_POLL_MS)
    await flush()
    expect(calls[calls.length - 1].method).toBe('usage.overview')
    expect(calls[calls.length - 1].params.parts).toBe('limits')

    // Blur / hide immediately stops all timers.
    ctrl.setDocumentActive(false)
    expect(ctrl.pollingActive()).toBe(false)
    expect(timers.timers.size).toBe(0)

    // Re-focus then close immediately stops all timers.
    ctrl.setDocumentActive(true)
    expect(ctrl.pollingActive()).toBe(true)
    ctrl.close()
    expect(ctrl.pollingActive()).toBe(false)
    expect(timers.timers.size).toBe(0)
  })
})

describe('insights command palette entries', () => {
  test('exposes app.machines and app.usage palette commands', () => {
    expect(INSIGHTS_COMMANDS.map((c) => c.id)).toEqual(['app.machines', 'app.usage'])
  })
})
