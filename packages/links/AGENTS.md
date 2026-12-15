# Verde Links

Follow the [root rules](../../AGENTS.md). Run from this package with Bun and the root lease conventions.

- Install with `bun install --frozen-lockfile`. Keep `bun.lock` current.
- Verify with `bun run typecheck` and `bun run test`. Tests run in Miniflare with local D1 and R2. Use `bun run test`, since `bun test` bypasses Vitest.
- For local development copy `.dev.vars.example` to `.dev.vars` once, run `bun run wrangler d1 migrations apply links-db --local`, then `bun run dev`. Lease the ports and stop the server when finished.
- Run `bun run smoke -- http://localhost:8787 /path/to/verde` only against a running local Worker. It creates and deletes real links there.
- `wrangler.jsonc` is local only. Never run Alchemy for local development. `bun run deploy`, `bun run destroy`, remote migrations and DNS changes each require explicit human authorization. Keep `VERDE_LINKS_MANAGE_DNS` unset unless wildcard DNS changes have separate approval.
- Keep the v1 JSON contract aligned with the Verde CLI. Keep user content off the apex. Never commit secrets, log tokens or persist raw IP addresses.
- Production is stage `prod`. Deploy only with explicit approval, using the commands in `README.md` (Production). Run `scripts/preflight.ts` first. Secrets stay in `~/.config/verde-links/production.env`; never print them or the Cloudflare token.
