import { createFileRoute } from '@tanstack/solid-router'
import { env, waitUntil } from 'cloudflare:workers'

import { installScript } from '../lib/curl-install-script'
import { recordScriptRequest } from '../lib/install-metrics'

export { installScript } from '../lib/curl-install-script'

export const Route = createFileRoute('/install.sh')({
  server: {
    handlers: {
      GET: async ({ request }) => {
        // Counting must never delay or fail the script download.
        waitUntil(
          recordScriptRequest(env.INSTALL_METRICS_DB, request).catch((error) =>
            console.error('install metrics: script request not recorded', error),
          ),
        )
        return new Response(installScript, {
          headers: {
            'Content-Type': 'text/x-shellscript; charset=utf-8',
            // Browsers and proxies may still cache; the edge Worker runs per request.
            'Cache-Control': 'public, max-age=600',
          },
        })
      },
    },
  },
})
