import { expect, test } from 'bun:test'
import { dynamicModelOptions, effortLabel, effortOptionsFor, modelOptionsFor } from './models'

test('Muse Ember has exact efforts in static and live catalogs without changing Wonder', () => {
  const expected = [null, 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']
  expect(effortOptionsFor('muse', 'muse-ember-1.0').map(row => row.value)).toEqual(expected)
  const live = dynamicModelOptions('muse', [{ model_id: 'muse-ember-1.0' }, { model_id: 'muse-wonder-1.0' }])
  expect(live[0].efforts.map(row => row.value)).toEqual(expected)
  expect(live[0].efforts.at(-1).label).toBe('Max')
  expect(live[1].efforts.at(-1).label).toBe('Ultra')
  expect(live[1].efforts.some(row => row.value === 'minimal')).toBe(false)
  expect(modelOptionsFor('muse')[0].value).toBe('muse-wonder-1.0')
  expect(modelOptionsFor('muse').filter(row => row.value.includes('ember')).map(row => row.value)).toEqual(['muse-ember-1.0'])
})

test('Codex defaults to GPT-6.3 Astra and maps live codex_effort_values', () => {
  const staticModels = modelOptionsFor('codex')
  expect(staticModels[0].value).toBe('gpt-6.3-astra')
  expect(staticModels[0].label).toBe('GPT-6.3 Astra')
  expect(staticModels[0].description).toBe('Our most capable and intuitive model.')
  expect(effortOptionsFor('codex', 'gpt-6.3-astra').map(row => row.value)).toEqual([
    null,
    'low',
    'medium',
    'high',
    'xhigh',
    'max',
    'ultra',
    'persistent',
  ])
  expect(effortOptionsFor('codex', 'gpt-6.2-sol').map(row => row.value)).toEqual([
    null,
    'low',
    'medium',
    'high',
    'xhigh',
    'max',
    'ultra',
  ])
  expect(effortLabel('ultra')).toBe('Ultra')
  expect(effortLabel('persistent')).toBe('Persistent')

  const live = dynamicModelOptions('codex', [
    {
      model_id: 'gpt-6.3-astra',
      model_name: 'GPT-6.3-Astra',
      description: 'Our most capable and intuitive model.',
      codex_effort_values: ['low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'persistent'],
    },
    {
      model_id: 'gpt-6.2-sol',
      model_name: 'GPT-6.2-Sol',
      codex_effort_values: ['low', 'medium', 'high', 'xhigh', 'max', 'ultra'],
    },
    {
      model_id: 'gpt-6-luna',
      model_name: 'GPT-6-Luna',
    },
  ])
  expect(live[0].description).toBe('Our most capable and intuitive model.')
  expect(live[0].efforts?.map(row => row.value)).toEqual([
    null,
    'low',
    'medium',
    'high',
    'xhigh',
    'max',
    'ultra',
    'persistent',
  ])
  expect(live[0].efforts?.at(-2)?.label).toBe('Ultra')
  expect(live[0].efforts?.at(-1)?.label).toBe('Persistent')
  expect(live[1].efforts?.map(row => row.value)).toEqual([
    null,
    'low',
    'medium',
    'high',
    'xhigh',
    'max',
    'ultra',
  ])
  expect(live[2].efforts?.map(row => row.value)).toEqual([
    null,
    'low',
    'medium',
    'high',
    'xhigh',
    'max',
  ])
})

test('Claude defaults to opus (Opus 5.6) and keeps the pinned 5.5 versions selectable', () => {
  const claude = modelOptionsFor('claude')
  expect(claude[0]).toMatchObject({ value: 'opus', label: 'Default (Opus 5.6)' })
  expect(claude.filter(row => row.value === 'opus')).toHaveLength(1)
  expect(claude.some(row => row.value === 'default')).toBe(false)
  expect(claude.find(row => row.value === 'opus[1m]').label).toBe('Opus 5.6 (1M context)')
  expect(claude.find(row => row.value === 'sonnet').label).toBe('Sonnet 5.6')
  expect(claude.find(row => row.value === 'claude-opus-5-5').label).toBe('Opus 5.5')
  expect(claude.find(row => row.value === 'claude-sonnet-5-5').label).toBe('Sonnet 5.5')
  for (const model of ['claude-opus-5-5', 'claude-sonnet-5-5']) {
    expect(effortOptionsFor('claude', model).map(row => row.value)).toEqual([null, 'low', 'medium', 'high', 'xhigh', 'max'])
  }
})
