# Repository rules

- Read the relevant code and scoped instructions; follow existing patterns.
- Make the smallest correct change. Preserve unrelated user/agent work.
- Finish implementation and relevant verification; report results and limitations briefly.
- Never restart Verde from a Verde-hosted session. Build, then ask the user to relaunch.
- Do not create worktrees, switch from the master branch, or open PRs unless the human user asks for it.

## Verification

Run commands from the repository root. Use the narrowest check during iteration.

| Change | Final verification |
| --- | --- |
| Routine desktop feature/UI, including provider/chat UI | `mise run dev-build` |
| Daemon, CLI, provider bridge executable, or other non-GUI artifact | Owning build/test target; `mise run build` only when the bridge executable, payloads, or installer changed |
| Packaging, installation, runtime payloads, loader paths | `mise run build-verify-install` |
| Documentation only | Check diff and references; no build |

`dev-build` installs only `verde-gui`; it skips auxiliary executables, payloads, and tests. `packages/daemon` targets (`daemon-exe`, `daemon`) install into `packages/daemon/zig-out`, which Verde never launches; the running app uses the root `zig-out/bin/verde-daemon`, installed only by the root `zig build daemon --release=safe -Dbrowser-backend=native_webview` or `mise run build`, and picked up on the next relaunch. Do not append a full build merely because Zig changed. `tmp/` holds scratch notes, not build instructions; ignore any build commands quoted there. Use LLVM; the self-hosted x86 backend miscompiles Verde. Never use bare `zig build` (broken Debug + WPE defaults). Lower-level targets need `--release=safe -Dbrowser-backend=native_webview`.

- Keep tests separate from build/install. Do not add a second isolated-prefix build to routine verification.
- When retrying a failed, unpublished release, reuse its existing version/tag after fixing and verifying the failure; update that draft’s release notes. Do not create a new version solely because CI failed. Never move a successfully published release tag.
- SDK/dependency changes must keep `package.json`, `package-lock.json`, and `bun.lock` synchronized wherever both lockfiles are tracked. Release CI uses Bun's lockfile; an npm-only update is incomplete.
- Before tagging a release, run the workflow's frozen dependency installs from clean temporary copies of the root and web package manifests/lockfiles, using the Bun versions configured in `.github/workflows/release.yml`. Verify `bun install --frozen-lockfile --production` at the root and `bun install --frozen-lockfile` for `packages/web_app`; neither may change its lockfile. Existing `node_modules`, successful builds, and provider tests do not replace this check. Preserve the developer's installed dependencies and include SDK/version changes and release fixes in the release notes.
- Prefer `headless-test` for core work and `runtime-test` for remote runtime work. Reserve aggregate `test` for cross-cutting/test-infrastructure changes or explicit requests. Use `test-compile` only for targets that cannot execute tests.
- Iterate with `-Dtest-filter=<name substring>` (repeatable) on `test`, `test-compile`, `runtime-test`, and `daemon-test`; it compiles only matching tests, far faster than the ~100 MB full desktop runner. Run the unfiltered target once at the end only if the change is cross-cutting.
- Providers, daemon store/RPC, and sessionizer tests belong to `daemon-test` (rooted at `daemon_main.zig`), not the desktop `test` runner. Register each module in exactly one of `desktop_test_root.zig` or `daemon_main.zig`.
- Zig never prunes `.zig-cache`; `mise run prune-zig-cache` deletes the repo caches when no Zig build is running.
- Register tests once per aggregate runner. Use temporary state, loopback fixtures, finite deadlines, and deterministic teardown; no live providers, user daemon, network services, or persistent user state. Closing a descriptor from another thread is not cancellation.
- If a test stalls for 60 seconds, inspect its named test and process/thread wait state.

## Lean tests
Test our behavior, not the framework, and never add a test just to have one.

Every test must catch a real bug in our own code that nothing else would catch. If you can't name that bug in one sentence, don't write the test.

Don't write:
- Tests that only restate config or constants (asserting a setting equals the value you just set).
- Tests of a gem, framework, or library's own behavior (Rails, Sidekiq, ActiveRecord validations you only declared).
- Tests that duplicate an existing test of the same path, just at another layer or in another file.
- Tests that mock everything and then assert the mocks were called. Those test the implementation, not the behavior.
- Over-defensive edge cases for inputs that can't reach the code.
- New test files for a one- or two-line change that existing tests already cover.

Do:
- Before adding a test, search for an existing one that covers the path, and extend it instead.
- Prefer one behavior-level test (request, job run, public method) over several unit tests of internals.
- Keep setup minimal: reuse fixtures and factories, and create only the records the assertion needs.
- A bug fix gets one regression test that fails without the fix.
- Slow tests need a reason. Never sleep, and don't loop hundreds of records when a handful proves the point.

## Shared resources and runtime safety

- Run builds, installs, and migrations that touch shared resources (`build`, `deps`, `db`) as `verde lease run --owner <your Verde thread id> -- <command>` (the owner makes your chat show "Queued · build" / "Building" in the sidebar), as a background task when the wait may outlast your shell timeout. Build/test leases are scoped to the exact command and working directory on this machine, so different build/test commands and work on other connected devices run in parallel without blocking each other. It queues only for matching commands or exclusive resources (`deps`, `db`, `browser`, `port:<n>`), holds the lease only while the command runs, and releases on exit. When an identical command is already running, or just succeeded, on unchanged sources, it shows that run's output and exit status instead of running it again. When files changed after that run started, it lists them and runs again afterwards. Read its `verde lease:` lines before trusting a result. Never wait with `sleep`, `pgrep`, or timed retry loops.
- Lease each independent build or test gate separately. Do not hold `build` across a script bundling an entire verification suite; queued work must get a turn between gates.
- Use `acquire_lease` only for shared work that is not one command (`browser`, `port:<port>`, a dev server): short TTL, renew while working, release when done. Ordinary reads and short focused tests need no lease.
- Use tracked processes/sessions when available; no hidden `nohup`, `disown`, `setsid`, or bare `&`. Clean up owned processes and release on success, failure, or cancellation. Report resource/process cleanup.
- Never force leases, kill others' processes, reuse their ports, or restart Verde without explicit authorization. Target an explicit workspace for shared browser work; never navigate or close another pane's browser.
- `wait_for_process: completed` is not success: check status, exit code, signal, and cancellation reason.
- Inside Verde, do not run `mise run dev`, `mise run dev-term`, `zig build run`, `pkill verde`, or generated desktop binaries. `mise run dev-build` is safe.
- External runtime checks use `mise run dev`. CLI checks require `verde live status --json` with `ok: true`, stable `--pane` IDs, `--project current`, and both exit-code/JSON checks. Discover commands with `verde capabilities --json`; close test panes and remember sends create real threads.
- Prefer `send_terminal_key`; inspect the target before consequential input. Raw `terminal.write` can restart sessions and execute existing input.
- Logs: `~/.local/share/verde/Native/logs/verde.stderr.log`. Never log clipboard contents.

## Text surfaces

- Any new surface that shows content text (messages, transcripts, logs, output, details, errors) must let the user select it (drag, double-click word, triple-click line/message), see the highlight, and copy it (platform copy shortcut plus a right-click/long-press Copy; select-all where a whole block makes sense), on desktop, web, and mobile alike. Skip it only where selection does not make sense: controls and chrome such as buttons, chips, menus, sidebar rows, tabs, and badges. Desktop specifics: [UI rules](packages/desktop/src/ui/AGENTS.md#selectable-text).
- New interactive UI (panels, modals, sheets, menus, settings pages, forms) must be fully keyboard operable on desktop, web, and mobile hardware keyboards: Tab/Shift+Tab reach every control in visual order, a visible focus ring appears on keyboard focus (not on mouse click), Enter/Space activates, arrows move within lists, menus, tab strips, and sliders, Escape closes the topmost layer, and focus scrolls into view. Keys go to the topmost layer only. A new control you can only reach with the pointer is unfinished. Desktop specifics: [UI rules](packages/desktop/src/ui/AGENTS.md#keyboard-access).
- Pointer surfaces show the right cursor (desktop and web): an I-beam over selectable text and text inputs, a pointer (hand) over buttons, chips, dropdowns, links and clickable rows, resize/grab shapes for drag handles, and the arrow over plain chrome. A new clickable or selectable region without its cursor is unfinished. Desktop specifics: [UI rules](packages/desktop/src/ui/AGENTS.md#cursors).

## Zig 0.17

- Discover standard-library/dependency APIs with `zigdoc`; do not copy older Zig examples.
- Language removals in 0.17: no `@cImport` (declare small APIs with `extern "c"`; translate headers in `build.zig` with `b.addTranslateC` and import the module), no `**` array/string repeat (use `@splat`), no `errdefer |err|` capture, and no `void{}` literal (use `{}`). `@hasDecl` matches only `pub` declarations.
- Prefer 0.17 stdlib/builtin APIs: `std.Io`, `std.lang` (`std.lang.Optimize` tags `.debug`, `.safe`, `.fast`, `.small`), `allocator.print` / `printSentinel`, `@backingInt` / `@fromBackingInt`, `std.process.executablePathAlloc` / `executableDirPath`, `std.mem.trimStart` / `trimEnd`, `std.ascii.findIgnoreCase*`, `std.Io.net.HostName.fromUri` (DNS names only: it rejects IP literals and `_`, so URL origins use `uri.host.?.toRaw`), `std.bit_set.{Static,Dynamic,Integer,Array}` (starting `.empty`), `std.heap.SafeAllocator`, `builtin.target.{os,cpu,abi,ofmt}`, and struct-of-arrays `@typeInfo` (`field_names`, `field_types`, `field_attrs`) for structs and unions.
- In `build.zig`, use `b.root`, `run.addPassthruArgs()`, and `b.pathList(...)` for `addFmt`. Install paths exist only at make time: pass `.{ .relative = .{ .base = .install_prefix } }` (or `deployed_*`) lazy paths instead of reading prefixes during configure. The configure cache does not hash the environment: read env vars only through the file's `envVar` helper, which opts out of that cache.
- Containers start `.empty`; pass allocators to operations/deinit and use `errdefer` for fallible cleanup. `zig ast-check` checks syntax, not API compatibility.
- Use `camelCase` functions, `snake_case` values, `PascalCase` types, `SCREAMING_SNAKE_CASE` constants, and explicit typed literals.
- File order: module doc, optional `Self`, imports, logger. Methods: init/deinit, public API, helpers. Keep functions focused; comments explain why (`///` for public API). Follow existing inline-test registration.

## Scoped rules

Read the relevant file before working on that subsystem, including changes from outside its directory:

- [Desktop architecture and subsystem index](packages/desktop/AGENTS.md)
- [Palette renderer and crisp UI chrome](packages/palette/AGENTS.md)
- [Web client and gateway](packages/web_app/AGENTS.md)
- [Website](packages/website/AGENTS.md)
- [Verde Links](packages/links/AGENTS.md)
- [Tree-sitter package](packages/zig_treesitter/AGENTS.md)
- [Browser inspector](packages/browser_extensions/inspector/AGENTS.md)
- [Mobile client core](packages/client_core/AGENTS.md)
- [iOS app](packages/mobile_ios/AGENTS.md)
- [Android app](packages/mobile_android/AGENTS.md)
