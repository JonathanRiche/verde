import { defineConfig } from 'vitest/config'
import { cloudflareTest, readD1Migrations } from '@cloudflare/vitest-pool-workers'

export default defineConfig({
  plugins: [
    cloudflareTest({
      wrangler: { configPath: './wrangler.jsonc' },
      miniflare: {
        bindings: {
          MIGRATIONS: await readD1Migrations('./migrations'),
          ADMIN_TOKEN: 'test-admin',
          IP_HASH_SALT: 'test-salt',
          REPORT_WEBHOOK_URL: '',
        },
      },
    }),
  ],
})
