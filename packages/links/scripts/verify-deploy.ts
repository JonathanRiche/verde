// Read-only check of deployed Verde Links resources (names, lifecycle, routes, domains).
import { createCloudflareApi } from 'alchemy/cloudflare'
const api = await createCloudflareApi()
const get = async (p: string) => ((await (await api.get(p)).json()) as { result: any }).result
const a = `/accounts/${api.accountId}`
const buckets = (await get(`${a}/r2/buckets`)).buckets.filter((b: any) => /links/i.test(b.name))
for (const b of buckets) {
  console.log('r2 bucket', b.name)
  console.log('  lifecycle', JSON.stringify((await get(`${a}/r2/buckets/${b.name}/lifecycle`)).rules))
}
for (const d of (await get(`${a}/d1/database`)).filter((d: any) => /links/i.test(d.name)))
  console.log('d1', d.name, d.uuid)
const scripts = (await get(`${a}/workers/scripts`)).filter((s: any) => /links/i.test(s.id))
for (const s of scripts) {
  console.log('worker', s.id)
  console.log('  crons', JSON.stringify((await get(`${a}/workers/scripts/${s.id}/schedules`)).schedules))
}
for (const d of (await get(`${a}/workers/domains`)).filter((d: any) => d.zone_name === 'verdeai.link'))
  console.log('custom domain', d.hostname, '->', d.service)
const zone = (await get('/zones?name=verdeai.link'))[0]
for (const r of await get(`/zones/${zone.id}/workers/routes`)) console.log('route', r.pattern, '->', r.script)
