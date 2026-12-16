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

## Updating a link in place

The device that published an active link can replace its files and keep the slug and the URL. Each update refreshes the expiry to 24 hours from finalize (the publish lifetime). It is capped at `MAX_LIFETIME_SECONDS` (7 days) after the first publish, and never moves earlier. A link past that limit keeps serving until it expires, but further updates get `410 lifetime_exceeded`. The flow is in `src/api/updates.ts`:

1. `POST /api/v1/links/<slug>/updates` takes the publish manifest (`kind`, `files`, optional `title`). It runs the same file, size, extension and name checks as a fresh publish. It returns `201` with `update_id`, `version`, `upload_base` and `missing`, plus `expires_at` (unchanged until finalize), `refreshed_expires_at` and `max_expires_at`.
2. `PUT <upload_base><path>` uploads each file. The body is checked against the declared size and SHA-256.
3. `POST /api/v1/links/<slug>/updates/<update_id>/finalize` makes the new version live. It returns the link details with the new `expires_at`, plus `previous_expires_at` and `max_expires_at`.

Rules:

- Other devices get `403`. Expired links get `410`, disabled links `451`, and links still being published `409`.
- Each link allows `MAX_UPDATES` updates (default 50). Daily device byte quotas count the new size in place of the old one.
- An omitted `title` keeps the current one.
- Starting a new update replaces an unfinished one, and the replaced update's id then gets `409`.

Every update uploads all files afresh, so no object is older than its version. The bucket's two-day lifecycle rule on `free/` therefore never removes a live link's files, even for a link kept up to seven days.

Versions live under `<root>.v<n>-<update_id>/` in R2, and a staged update's manifest under `<root>.update/`. Path segments can't start with a dot (except `.well-known`), so neither prefix can collide with user files.

Finalize scans the staged HTML. It then swaps the link's storage prefix and its file rows in one D1 batch, and deletes the replaced objects. Nothing changes for visitors until that batch commits. Serving reads the prefix together with each file row, so both always name the same version.

Link details and the public manifest include `version`. Clients ignore unknown fields, so older clients are unaffected. Content is served `Cache-Control: public, no-cache` with a weak `ETag` (version, plan and badge state; for HTML pages also the badge's remaining-time text). An update therefore shows on the next load. In production, Cloudflare strips the ETag from inline HTML pages, so those are simply refetched; other files revalidate with `304`.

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
