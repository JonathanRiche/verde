# Opening a public Verde Link

`verde links open <slug> [--json]` also accepts a public HTTPS link or
`verde://links/open?slug=<slug>`. The CLI sends only the slug to the local
daemon. The daemon uses `VERDE_LINKS_URL` from its own environment (default
`https://verdeai.link`). For local Worker development set it to
`http://localhost:8787` before starting a scratch daemon.

Each open creates a fresh directory under the usual managed workspace root,
`<Verde data root>/workspaces/links/<title>-<slug>`. Empty titles become
`link`. Existing directories get skipped in favor of suffixes starting at
`-2`. The daemon verifies the public manifest and SHA-256 of each download,
then registers the directory and starts a supervised chat using the user's
new-chat defaults. Paired clients need both `repository:write` and
`chat:write` for `links.open`.

## What can run when a workspace opens

- The desktop periodically loads process definitions from `verde.toml`.
  Watch and restart policies can restart previously started processes.
  The browser's dev-server action can launch a configured process. The
  same file can select other folders, set a working directory, and request
  symlink projection. Imports rename it before workspace registration and
  skip managed-folder initialization. See [stack configuration](../packages/desktop/src/workspace/stack.zig),
  [workspace folders](../packages/desktop/src/workspace/folders.zig) and
  [process polling](../packages/desktop/src/state.zig).
- The [workspace creation and turn handlers](../packages/desktop/src/terminal/sessionizer.zig)
  do not start a terminal, run setup scripts, install dependencies, invoke
  mise, or launch a devcontainer on import. They can inspect Git origins
  and start the selected provider. The import rejects all dot-prefixed
  path components except `.well-known`. This excludes Git metadata and
  hooks, `.envrc`, `.mise.toml`, `.devcontainer`, `.mcp.json`, and local
  provider settings and hooks such as `.codex/hooks.json`,
  `.claude/settings.local.json` and `.cursor/hooks.json`.
- The [downloader](../packages/desktop/src/daemon/links.zig) appends
  `.from-link` to these names at every depth, ignoring ASCII case.
  - `verde.toml`, `verde.yml`, `verde.yaml`, `mise.toml`, `mise.local.toml`,
    `devcontainer.json`, `setup.sh`, `node_modules` and bare Git `HEAD`
  - `opencode.json`, `opencode.jsonc`, `AGENTS.md`, `AGENTS.override.md`,
    `CLAUDE.md`, `CLAUDE.local.md`, `GEMINI.md` and `GROK.md`
- Files are created exclusively with no executable bits. Review content
  before restoring any names, running commands, or installing dependencies.
  The opening prompt asks the agent to obtain permission first.
  [Supervised mode](../packages/desktop/src/chat/send_runner.zig) requests
  provider approvals and a workspace sandbox where supported. Enforcement
  varies by provider. User-level hooks and provider settings still apply.

## Desktop integration

Run the updated Linux release's `./install-local.sh` to register the hidden
URL handler, or replace the macOS app bundle with the updated build. Relaunch
Verde after the old daemon has drained and stopped. Paired access also
requires the updated `verde-web` gateway. The Windows preview installer
does not register the URL scheme.
