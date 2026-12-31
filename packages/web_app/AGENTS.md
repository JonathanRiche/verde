# Web client and gateway

Follow the [root rules](../../AGENTS.md). This Solid/Vite client and Zig gateway are detached daemon clients: `core.snapshot` / `core.changes`, `chat.turn.start`, and `session.*`. They must survive desktop closure; no Desktop Live/mock fallback.

## Commands

Run from the repository root. Token fixtures, serving, and tunnel examples: [README](README.md).

| Work | Command |
| --- | --- |
| Focused checks | `mise run web-app-types`, `mise run web-app-test`; JS tests: `bun test` in this package |
| Final gateway/UI build | `mise run web-app` |
| HMR gateway | `mise run web-app-run -- --token-file <path>` |
| HMR UI | `mise run web-app-dev` |

Browser-facing port is **6783**; the HMR gateway uses **7420**, with Vite proxying `/login`, `/auth`, `/api`, and `/ws`. Built SPA mode serves everything on 6783 without Vite. Bind loopback, respect port leases, and never substitute Vite's default 5173.

## Security contract

- Bind only `127.0.0.1`, `localhost`, or `::1`. Keep the daemon socket host-private; the gateway is the network adapter.
- Require an owner-only, regular, non-symlink token file containing at least 32 printable bytes. Pass its path via `--token-file` / `VERDE_WEB_TOKEN_FILE`; never accept raw `--token`, `VERDE_WEB_TOKEN`, query tokens, or `X-Verde-Token`.
- Browser sessions are bounded, in-memory, `HttpOnly; SameSite=Lax`; API clients may use Bearer auth. Never expose credentials in URLs, process arguments, logs, screenshots, or support output.
- Sign-in by approval ([contract](../../docs/web-sign-in.md)) lives in `signin.zig`. An approved browser is a paired device (`AuthContext.pair` with `browser`), never an owner session: use `usesCookie()` for origin checks and `isBrowserSignIn()` for what no browser may do. Its secrets exist only in `HttpOnly` cookies; keep them out of bodies, links and logs. A browser never answers another sign-in.
- Only liveness-only `GET /healthz`, login pages/scripts, and trusted static assets are public. Redirect unauthenticated app navigation to login; authenticate APIs and the exact `GET /ws` upgrade.
- Serve static files only from the trusted built SPA. No permissive CORS, arbitrary directory browsing, or repository HTML/SVG previews. Authenticated `/api/file` and `/api/preview` serve workspace documents from chat links (PDF/office) only after `served_files.zig` opens a regular file beneath a held root directory descriptor (`openat2` with `RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS` on Linux; a no-follow component walk elsewhere) for a registered workspace path or repository binding root from daemon `workspace.list` (cached a few seconds); anything else is `403 path_outside_workspace`, and without a live daemon nothing is served. Keep extension checks and the office-preview size limit after that confinement; `/api/file` streams without a size ceiling (see [route contract](README.md#workspace-file-route)); executable types (HTML/SVG/JS/WASM) are refused inline and served only as `?download=1` attachments (`application/octet-stream`, `nosniff`). Serve from the authorized descriptor; office conversion uses a private temporary copy and cache reads reject symlinks and special files. `/api/attachment/video` never takes a path: the daemon confirms the named chat carries the attachment id, and only video bytes from the attachment store are streamed ([contract](README.md#attached-video-route)); its host-path lookup (`chat.attachment.video`) stays blocked for every RPC client.
- `X-Verde-File-Pass` authorizes only slices (`from`/`to`) from `GET`/`HEAD /api/file` of the one path, file version and paired device it was issued for ([contract](README.md#file-passes)). Issue one only after opening the file through the same confinement. Keep only hashes in memory, bounded and for one hour of `bootMillis`; on every use re-check the device with the daemon, the confinement and the version (412 when it changed). GET slices wait in `slice_queue.zig` for their turn (one per pass) without a connection slot; repeat all of these checks when it comes, and answer a request that lost its place instead of only closing it. Slice responses never carry standard range or validator headers. Clear passes with the device's other credentials.
- Preserve plain loopback/SSH access. Trusted proxy mode accepts one configured origin's complete exact Tailscale-style HTTPS envelope; reject partial/mixed/duplicate or standard `Forwarded` headers. No public bind/NAT, Funnel, or arbitrary public proxy; use ownership-checked `verde-server serve --tailscale` or local SSH forwarding. Never overwrite user tunnels.

## Terminal and PWA

- Extend `web/src/lib/ghostty_vt.ts`; use official SIMD128 wasm, no third-party wrappers. Keep its commit aligned with desktop `build.zig.zon`; pin/hash/bump procedure: [NOTICE](web/src/assets/ghostty-vt.NOTICE.md).
- `web/public/sw.js` must not cache `/api`, `/auth`, `/login`, `/healthz`, or `/ws`. Manifest/service-worker changes may require a hard refresh.
