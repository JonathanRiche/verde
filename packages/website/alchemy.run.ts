import alchemy from 'alchemy'
import { D1Database, TanStackStart } from 'alchemy/cloudflare'
import { CloudflareStateStore } from 'alchemy/state'

const useCloudflareState = process.env.ALCHEMY_STATE_TOKEN != null

const app = await alchemy('verde-website', {
  phase: process.argv.includes('--destroy') ? 'destroy' : 'up',
  stateStore: useCloudflareState
    ? (scope) =>
      new CloudflareStateStore(scope, {
        scriptName: 'verde-website-state',
      })
    : undefined,
})

const installStatsToken = process.env.INSTALL_STATS_TOKEN
if (!installStatsToken && !process.argv.includes('--destroy')) {
  throw new Error(
    'INSTALL_STATS_TOKEN is not set: add it to packages/website/.env (the bearer token for /api/install-stats)',
  )
}

// Install metrics for /install.sh (see src/lib/install-metrics.ts).
const installMetricsDb = await D1Database('install-metrics', {
  name: 'verde-website-install-metrics',
  migrationsDir: 'migrations',
  adopt: true,
})

export const worker = await TanStackStart('website', {
  entrypoint: 'dist/server/server.js',
  assets: 'dist/client',
  noBundle: false,
  adopt: true,
  bindings: {
    INSTALL_METRICS_DB: installMetricsDb,
    INSTALL_STATS_TOKEN: alchemy.secret(installStatsToken ?? ''),
  },
  dev: 'rm -rf node_modules/.vite && bun vite dev --port 3000',
  domains: [
    { domainName: 'openverde.ai', adopt: true },
    { domainName: 'open-verde.com', adopt: true },
    { domainName: 'verdeai.dev', adopt: true },
    { domainName: 'verdeapp.dev', adopt: true },
    { domainName: 'verdeeditor.com', adopt: true },
  ],
  wrangler: {
    main: 'dist/server/server.js',
    transform: (spec) => ({
      ...spec,
      compatibility_date: '2026-04-28',
      compatibility_flags: Array.from(
        new Set([...(spec.compatibility_flags ?? []), 'nodejs_compat']),
      ),
      observability: {
        enabled: true,
      },
    }),
  },
})

console.log({ url: worker.url })

await app.finalize()
