import { createFileRoute } from '@tanstack/solid-router'
import { env } from 'cloudflare:workers'

import { parseInstallPing, recordInstallPing } from '../../lib/install-metrics'

/** Anonymous completed-install ping sent by /install.sh (opt out: VERDE_NO_TELEMETRY=1 or DO_NOT_TRACK=1). */
export const Route = createFileRoute('/api/install-ping')({
  server: {
    handlers: {
      POST: async ({ request }) => {
        const body = (await request.text()).slice(0, 1024)
        const ping = parseInstallPing(body)
        if (!ping) return new Response('invalid install ping\n', { status: 400 })
        try {
          await recordInstallPing(env.INSTALL_METRICS_DB, request, ping)
        } catch (error) {
          console.error('install metrics: ping not recorded', error)
          return new Response(null, { status: 503 })
        }
        return new Response(null, { status: 204 })
      },
    },
  },
})
