# Verde Links

A Cloudflare Worker for temporary public static sites and files. The apex hosts the API and report form. Each snapshot gets a random subdomain. D1 tracks ownership, quotas and abuse reports. R2 holds uploaded bytes.

## Run locally

From `packages/links` with Bun and a current Node.js installation, run these commands. Skip the copy if you already have local secrets.

```sh
bun install --frozen-lockfile
cp .dev.vars.example .dev.vars
bun run typecheck
bun run test
bun run wrangler d1 migrations apply links-db --local
bun run dev
```

In another terminal, try the health check, review queue and CLI smoke test. The smoke test requires Bash, curl, jq and a Verde binary with `share` support. It isolates the device secret in a temporary home directory.

```sh
curl http://localhost:8787/api/v1/health
VERDE_LINKS_URL=http://localhost:8787 ADMIN_TOKEN=local-admin-only bun run admin -- reports
bun run smoke -- http://localhost:8787 ../../zig-out/bin/verde
```

For another port, set `ROOT_DOMAIN` to match, for example `bun run dev -- --port 8788 --var ROOT_DOMAIN:localhost:8788`. The hourly cleanup can be triggered locally with `curl http://localhost:8787/cdn-cgi/local/scheduled`.

Admin commands also include `disable SLUG --reason phishing`, `enable SLUG` and `block-device DEVICE_ID`. Supply `VERDE_LINKS_URL` and `ADMIN_TOKEN` in the environment.

## Infrastructure

`alchemy.run.ts` defines production resources. Deployment and destruction require explicit human approval. Keep `LINKS_ADMIN_TOKEN`, `LINKS_IP_HASH_SALT`, optional `LINKS_REPORT_WEBHOOK_URL` and Alchemy credentials out of source control. `ALCHEMY_STATE_TOKEN` enables Cloudflare state. Wildcard DNS requires separate approval, `VERDE_LINKS_MANAGE_DNS=1` and `LINKS_ZONE_ID`. Email routing and public launch setup are separate.
