// Read-only deploy preflight for Verde Links. Lists what already exists in the
// Cloudflare account/zone so conflicts are caught before `alchemy deploy`.
// Uses the Alchemy profile credentials (ALCHEMY_PROFILE / CLOUDFLARE_PROFILE, default "default").
// Never prints credentials. Makes GET requests only.
import { createCloudflareApi } from 'alchemy/cloudflare'

const ZONE = process.env.LINKS_ZONE ?? 'verdeai.link'
const api = await createCloudflareApi()

async function get<T>(path: string): Promise<T> {
  const res = await api.get(path)
  const body = (await res.json()) as { success: boolean; result: T; errors?: unknown }
  if (!res.ok || !body.success) throw new Error(`GET ${path} failed ${res.status}: ${JSON.stringify(body.errors)}`)
  return body.result
}

const zones = await get<{ id: string; name: string; status: string; plan?: { name: string } }[]>(
  `/zones?name=${ZONE}`,
)
if (!zones.length) throw new Error(`Zone ${ZONE} not found in account ${api.accountId}`)
const zone = zones[0]
console.log(`zone ${zone.name} id=${zone.id} status=${zone.status} plan=${zone.plan?.name}`)

type DnsRecord = { name: string; type: string; content: string; proxied: boolean }
// OAuth logins without a DNS scope get 403 here; report that instead of failing the whole preflight.
const records = await get<DnsRecord[]>(`/zones/${zone.id}/dns_records?per_page=500`).catch((error: Error) => {
  console.log(`\ndns records: UNAVAILABLE (${error.message.slice(0, 80)}...): credentials lack DNS read`)
  return null
})
if (records) {
  console.log(`\ndns records (${records.length}):`)
  for (const r of records) console.log(`  ${r.type.padEnd(6)} ${r.name} -> ${r.content}${r.proxied ? ' (proxied)' : ''}`)
}

const routes = await get<{ id: string; pattern: string; script?: string }[]>(`/zones/${zone.id}/workers/routes`)
console.log(`\nworker routes (${routes.length}):`)
for (const r of routes) console.log(`  ${r.pattern} -> ${r.script ?? '(none)'}`)

const domains = await get<{ hostname: string; service: string; zone_name: string }[]>(
  `/accounts/${api.accountId}/workers/domains`,
)
const inZone = domains.filter((d) => d.zone_name === ZONE)
console.log(`\nworker custom domains in zone (${inZone.length}):`)
for (const d of inZone) console.log(`  ${d.hostname} -> ${d.service}`)

const scripts = await get<{ id: string }[]>(`/accounts/${api.accountId}/workers/scripts`)
console.log(`\nworker scripts matching "links": ${scripts.filter((s) => /links/i.test(s.id)).map((s) => s.id).join(', ') || '(none)'}`)
const buckets = await get<{ buckets: { name: string }[] }>(`/accounts/${api.accountId}/r2/buckets`)
console.log(`r2 buckets matching "links": ${buckets.buckets.filter((b) => /links/i.test(b.name)).map((b) => b.name).join(', ') || '(none)'}`)
const dbs = await get<{ name: string; uuid: string }[]>(`/accounts/${api.accountId}/d1/database`)
console.log(`d1 databases matching "links": ${dbs.filter((d) => /links/i.test(d.name)).map((d) => d.name).join(', ') || '(none)'}`)

const conflicts = (records ?? []).filter(
  (r) => [ZONE, `www.${ZONE}`, `*.${ZONE}`].includes(r.name) && ['A', 'AAAA', 'CNAME'].includes(r.type),
)
console.log(
  !records
    ? '\nDNS conflicts: NOT CHECKED (no DNS read access)'
    : conflicts.length
    ? `\nCONFLICT: existing apex/www/wildcard records: ${conflicts.map((r) => `${r.type} ${r.name}`).join(', ')}`
    : '\nno apex/www/wildcard address records: custom domains and wildcard can be created',
)
