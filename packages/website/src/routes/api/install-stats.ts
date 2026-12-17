import { createFileRoute } from '@tanstack/solid-router'
import { env } from 'cloudflare:workers'

import { installStats, isAuthorized, parseWindow } from '../../lib/install-metrics'

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body, null, 2), {
    status,
    headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' },
  })

/**
 * Read-only install metrics. Requires `Authorization: Bearer $INSTALL_STATS_TOKEN`.
 * `?day=yesterday|today|YYYY-MM-DD` (UTC) or `?from=<ISO>&to=<ISO>` (to exclusive).
 */
export const Route = createFileRoute('/api/install-stats')({
  server: {
    handlers: {
      GET: async ({ request }) => {
        if (!(await isAuthorized(request, env.INSTALL_STATS_TOKEN))) {
          return json({ error: 'unauthorized' }, 401)
        }
        const window = parseWindow(new URL(request.url))
        if (typeof window === 'string') return json({ error: window }, 400)
        return json(await installStats(env.INSTALL_METRICS_DB, window))
      },
    },
  },
})
