import alchemy from 'alchemy'
import { D1Database, DnsRecords, R2Bucket, Worker } from 'alchemy/cloudflare'
import { CloudflareStateStore } from 'alchemy/state'
import { defaults } from './src/env'

function required(name: string) {
  const value = process.env[name]
  if (!value) throw new Error('Missing ' + name)
  return value
}

const secrets = {
  ADMIN_TOKEN: alchemy.secret(required('LINKS_ADMIN_TOKEN')),
  IP_HASH_SALT: alchemy.secret(required('LINKS_IP_HASH_SALT')),
  REPORT_WEBHOOK_URL: alchemy.secret(process.env.LINKS_REPORT_WEBHOOK_URL ?? ''),
}

const app = await alchemy('verde-links', {
  phase: process.argv.includes('--destroy') ? 'destroy' : 'up',
  stateStore: process.env.ALCHEMY_STATE_TOKEN
    ? (scope) => new CloudflareStateStore(scope, { scriptName: 'verde-links-state' })
    : undefined,
})

const bucket = await R2Bucket('links-content', {
  lifecycle: [
    {
      id: 'free-expiry',
      enabled: true,
      conditions: { prefix: 'free/' },
      deleteObjectsTransition: { condition: { type: 'Age', maxAge: 2 * 86400 } },
    },
  ],
})
const db = await D1Database('links-db', { migrationsDir: './migrations' })

// Independent of the Worker, so it is created even if a script upload fails.
if (process.env.VERDE_LINKS_MANAGE_DNS === '1') {
  await DnsRecords('links-wildcard', {
    zoneId: required('LINKS_ZONE_ID'),
    delete: false,
    records: [{ name: '*.verdeai.link', type: 'AAAA', content: '100::', proxied: true }],
  })
}

export const worker = await Worker('links', {
  entrypoint: './src/index.ts',
  compatibilityDate: '2026-04-28',
  bindings: {
    BUCKET: bucket,
    DB: db,
    ROOT_DOMAIN: 'verdeai.link',
    PUBLIC_SCHEME: 'https',
    ...defaults,
    ...secrets,
  },
  domains: ['verdeai.link', 'www.verdeai.link'],
  routes: [{ pattern: '*.verdeai.link/*' }],
  crons: ['17 * * * *'],
})

await app.finalize()
