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

## Link names

URLs are `<name>-<8 random>.verdeai.link` (or 10 random characters when unnamed). `POST /api/v1/links` accepts `name` (explicit, refused with `422 name_not_allowed` when it breaks the policy), `name_hint` (automatic: blocked words are dropped); `name: ""` or neither field means unnamed. A `title` alone never names a link: clients released before named links accept only ten-character slugs (see the compatibility test), and responses must stay backward-compatible with installed clients. The brand, term, reserved and domain-word lists live in `src/lib/names.ts`.

## Infrastructure

`alchemy.run.ts` defines production resources. Deployment and destruction require explicit human approval. Keep `LINKS_ADMIN_TOKEN`, `LINKS_IP_HASH_SALT`, optional `LINKS_REPORT_WEBHOOK_URL` and Alchemy credentials out of source control. `ALCHEMY_STATE_TOKEN` enables Cloudflare state. Wildcard DNS requires separate approval, `VERDE_LINKS_MANAGE_DNS=1` and `LINKS_ZONE_ID`. Email routing and public launch setup are separate.

### Production (stage `prod`)

First deployed 2026-12-15 to the account that owns `verdeai.link`:

| Resource | Name |
| --- | --- |
| Worker | `verde-links-links-prod` |
| R2 bucket | `verde-links-links-content-prod` |
| D1 database | `verde-links-links-db-prod` |

The Worker has the `free/` 2-day lifecycle rule on its bucket, the hourly cron `17 * * * *`, custom domains `verdeai.link` and `www.verdeai.link`, and the route `*.verdeai.link/*`.

- **Secrets** live outside the repo in `~/.config/verde-links/production.env` (0600) on the deploying machine. The file holds `LINKS_ADMIN_TOKEN`, `LINKS_IP_HASH_SALT` and `ALCHEMY_PASSWORD`.
- **Alchemy state** is local in `packages/links/.alchemy/` (gitignored) on that machine until `ALCHEMY_STATE_TOKEN` is set up.
- **Credentials.** The machine's Cloudflare login is an Alchemy **v2** OAuth profile (`~/.alchemy/profiles/default`), which this package's Alchemy 0.93 cannot read. `scripts/with-cloudflare-profile.sh` refreshes the profile with the v2 CLI and passes the short-lived access token to one command, without printing it.

```sh
export ALCHEMY_V2_CLI=/path/to/alchemy@2/bin/cli.js   # any alchemy 2.x install
scripts/with-cloudflare-profile.sh bun scripts/preflight.ts      # read-only: zone, routes, domains, conflicts
scripts/with-cloudflare-profile.sh bunx alchemy deploy --stage prod --env-file ~/.config/verde-links/production.env
scripts/with-cloudflare-profile.sh bun scripts/verify-deploy.ts  # read-only: resource names, lifecycle, cron, routes
```

The wildcard `*.verdeai.link` record (proxied `AAAA 100::`) is managed by Alchemy when `VERDE_LINKS_MANAGE_DNS=1` and `LINKS_ZONE_ID` are set; the production env file sets both. It is declared before the Worker and uses `delete: false`, so it never removes records. The OAuth profile needs the `dns.read` and `dns.write` scopes. Alchemy's default Basic scopes don't include them. In `alchemy@2.0.0-beta.79`, `alchemy profile edit --reconfigure cloudflare` fails with "Auth provider 'cloudflare' is not registered". The scopes were added on 2026-12-15 by running Alchemy's own `Cloudflare/Auth/OAuthClient` flow directly (browser consent).
