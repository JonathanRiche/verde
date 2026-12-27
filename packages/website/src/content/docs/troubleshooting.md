---
title: Troubleshooting
description: Provider readiness, browser and Design Mode support, updates, source-build errors, and runtime logs.
section: Reference
order: 9
slug: troubleshooting
---

## Provider prompt sending fails

If sending a prompt produces an error instead of streaming a reply, check in
this order:

1. **Is the provider installed?** Run `which codex`, `which opencode`, `which agent`, etc., from the shell Verde was launched in. GUI launches on some platforms inherit a different `PATH` than a terminal — relaunch Verde from a terminal if you suspect this.

   ```bash
   which codex
   which opencode
   which agent
   which pi
   which fx
   which grok
   ```

2. **Is the provider authenticated?** Re-run the provider's login command and confirm credentials are still valid:

   ```bash
   codex login
   agent login
   fx login
   grok login
   ```

   Claude Code is authenticated through its own SDK; Verde has no Verde-side
   login for it. Make sure the Claude Code binary and `node` are both reachable
   from the shell environment Verde was launched from. Pi authenticates with
   `pi login` or API keys in pi's own settings.

3. **Is the project imported?** Verde runs the provider against the imported project directory. A provider CLI in a different working directory will not see the same files.

4. **Check the logs.** Provider helper stderr is written to the runtime log alongside Zig panics. On Linux:

   ```bash
   tail -f ~/.local/share/verde/Native/logs/verde.stderr.log
   ```

For provider-specific setup, see [Provider setup](/docs/providers).

## A supervised Codex chat says that something can't be ended

When a Codex chat goes from full access to supervised, Verde first ends what the
chat still runs. In rare cases Codex can't end it and doesn't show it any more.
Verde then sends nothing supervised in that chat, because the rest may still be
running with full access. Other chats go on, and so does this one with full
access.

To end it, restart Verde's background service from a terminal outside Verde. This
also ends all running chats and terminals:

```bash
verde daemon restart --force
```

Then send the message again.

## Provider readiness does not update

After installing a provider CLI or completing its login flow, return to
**Connect an AI provider** and choose **Check again**. If its state still says
**CLI not found**, launch Verde from the same shell where the provider command
works; desktop launchers can inherit a different `PATH`. If it says **Sign-in
needed**, run the provider's login command outside Verde and retry. A timed-out
or failed probe appears as **Could not verify** and should be checked against
the runtime log.

Amp never appears on this screen because it is a terminal-only provider.
Custom ACP agents do not appear either; check their command under
**Settings → Providers → Custom ACP agents**.

## Linux browser runtime missing

The embedded browser pane on Linux uses the system WPE WebKit runtime — there
is no bundled Chromium. If the required libraries are missing, the installer
warns and prints the install command for your distribution. The libraries
Verde looks for are:

- `libWPEWebKit-2.0.so`
- `libWPEBackend-fdo-1.0.so`
- `libjavascriptcoregtk-6.0.so`
- `libEGL.so.1`
- `libGLESv2.so.2`

Install them by distribution:

| Distro       | Command                                                                                       |
| ------------ | --------------------------------------------------------------------------------------------- |
| Arch         | `sudo pacman -S wpewebkit wpebackend-fdo gst-plugins-good`                                   |
| Debian 13+   | `sudo apt-get update && sudo apt-get install libwpewebkit-2.0-1 libwpebackend-fdo-1.0-1 libjavascriptcoregtk-6.0-1 libegl1 libgles2 gstreamer1.0-plugins-good` |
| Fedora       | `sudo dnf install wpewebkit wpebackend-fdo gstreamer1-plugins-good`                           |
| openSUSE     | `sudo zypper install libWPEWebKit-2_0-1 libwpebackend-fdo-1_0-1 libjavascriptcoregtk-6_0-1 libEGL1 libGLESv2-2 gstreamer-plugins-good` |

You can also let the installer install them by setting
`VERDE_INSTALL_BROWSER_DEPS=1` before running it:

```bash
curl -fsSL https://verdeai.dev/install.sh | VERDE_INSTALL_BROWSER_DEPS=1 sh
```

## Linux browser pane fails on pages with audio or video

WPE WebKit plays media through GStreamer and needs the `autoaudiosink` element
from GStreamer's good plugins. Without it, opening any page with audio or video
crashes the page's web process. The runtime log shows
`GStreamer element autoaudiosink not found` followed by
`WPE web process crashed.` and an install hint, the browser status reports
**Failed** with the same message, and agent browser tools return a
`browser_crashed` error instead of waiting.

Check for the element with `gst-inspect-1.0 --exists autoaudiosink` (no output,
exit status 0 when present), then install the package and reload the page:

| Distro        | Package                      |
| ------------- | ---------------------------- |
| Arch          | `gst-plugins-good`           |
| Debian/Ubuntu | `gstreamer1.0-plugins-good`  |
| Fedora        | `gstreamer1-plugins-good`    |
| openSUSE      | `gstreamer-plugins-good`     |

Navigating, reloading, or restarting the browser loads the page in a new web
process. Some video formats (for example H.264) also need decoders from
`gst-libav` or `gst-plugins-bad` (package names vary by distribution); without
them WebKit reports those formats as unsupported instead of playing them.

## WebView2 on Windows

Windows native-webview builds use Microsoft WebView2. Windows systems that do
not include WebView2 need the Microsoft WebView2 Runtime installed separately,
and packaged builds must ship or locate `WebView2Loader.dll` next to
`verde.exe` or on the DLL search path. The Windows native-webview build also
requires the Microsoft WebView2 SDK headers at compile time.

## Design Mode has no screenshot

The element and region selector works with WPE WebKit on Linux, WKWebView on
macOS, and WebView2 on Windows. Selection screenshots currently require the
Linux WPE backend's frame-copy support. On macOS and Windows, Verde sends the
instruction and DOM context without an image; this is expected. See
[Design Mode](/docs/design-mode) for routing details.

## Update check or install fails

Open **Settings → App → Updates** and choose **Check now** again. Update checks and
installers need access to GitHub release metadata and assets. If the in-app
flow still fails, run:

```bash
verde update --json
```

The JSON error is suitable for scripts and issue reports. Standalone
Linux/macOS installs need `curl`; Windows uses PowerShell. A `verde-bin`
installation from the AUR needs either `yay` or `paru`; Settings shows a
copyable update command for your package manager. For standalone installs,
review the updater terminal for download or installation errors and keep Verde
open until the installer finishes. You can also use the install command on the
[homepage](/#install) to replace a standalone installation manually.

## Source-build errors

Source builds require Zig `0.17.1`; the UI toolkit is pure Zig, so no
windowing or font libraries are needed. The default browser backend uses the host platform webview instead
of bundled Chromium. Linux builds also require WPE WebKit development
packages. The supported invocation from the repo root is:

```bash
mise run build
```

If you must call the build directly:

```bash
zig build --release=safe -Dbrowser-backend=native_webview
```

Common pitfalls:

- **Bare `zig build` does not compile.** It defaults to Debug + the WPE `verde-browser-linux` helper, which hits a `crt1.o` linker error. Always pass `--release=safe -Dbrowser-backend=native_webview`, or use `mise run build`.
- **Running `zig build` from `packages/desktop`.** That installs to `packages/desktop/zig-out`, not the top-level `zig-out/bin/verde` the app launches from. Always build from the repo root.
For release-style local installs, use the packaged install scripts:

```bash
bash ./scripts/release/install-linux-local.sh
./scripts/release/install-macos-local.sh
```

## Reading the runtime logs

Verde writes runtime logs under its per-user data directory. On Linux, the usual
paths are:

- `~/.local/share/verde/Native/logs/verde.stderr.log`
- `~/.local/share/verde/Native/logs/last-crash.log`

Those files capture Zig panic output, provider helper stderr, and the last
panic marker written before the app aborted. If the app crashes, the
`last-crash.log` is the single best place to start.

Discover the exact pref path on your machine:

```bash
verde state path --json
```

## Inspecting the live app

While the app is running, you can inspect a lot without touching the UI:

```bash
verde live status --json | jq '.result.browser'
verde live panes --project current --json
verde live processes --json
verde live inspect --focused --json
```

Exit code `3` means the live server is not running or not ready — start the app
first. See [CLI reference](/docs/cli) for the full command surface and exit
codes.

## The session daemon

Chat turns and persistent terminal sessions run in a background session daemon
that outlives the desktop window. Useful properties when debugging:

- Closing or restarting the app does **not** kill running agent turns or
  terminal sessions; the GUI reattaches to them on the next launch.
- If the daemon stops while the desktop app is open, the app starts it again
  within seconds. With the app closed, it starts the next time something needs
  it. On Linux with systemd it runs in its own scope, so it does not stop just
  because the program that started it did.
- On Linux with systemd, each agent process and each terminal also runs in its own
  scope, so one that runs out of memory does not take the others or Verde down
  with it. All Codex chats share one Codex process, and all OpenCode chats one
  OpenCode service. `systemctl --user list-units 'verde-*'` lists them. Where there is no
  systemd user session, such as in most containers, they run without scopes.
- When a newer Verde starts against an older daemon, it asks the old daemon
  to finish and hand over. An idle daemon (no running terminal sessions, chat
  turns or managed processes) is replaced right away. A busy one keeps
  running, and Verde keeps working with it: chats, terminals and saving all
  continue, but features that need the new daemon (rewind, GitHub issues, pull
  request checks and merge, Usage) are hidden or say they need the updated
  background service. While the app is open, Verde checks again about every
  15 seconds and upgrades the daemon once that work ends. Restarting the app
  does not end it, because terminal sessions survive the app.
- To upgrade now, choose **Restart now** in the notice above the chat
  composer (or **Restart background service now** in the command palette), or
  run `verde daemon restart --force`. This ends the old daemon's running
  terminal sessions and chat turns. Without `--force`, `verde daemon restart`
  only restarts an idle daemon and lists what is still running.
  `verde daemon status` shows the daemon's version and whether an upgrade is
  waiting.
- The store upgrade happens when the new daemon starts. Downgrading is not
  supported: an older Verde cannot open a store a newer one has upgraded, and
  its daemon exits with `SchemaTooNew` (nothing is changed or deleted).
  Install the newer Verde again to get back to your data.
- `verde session list --json` shows daemon-owned terminal sessions even while
  the desktop app is closed.

## Getting help

- [GitHub issues](https://github.com/JonathanRiche/verde/issues) for bugs and feature requests.
- To report a bug with the relevant log lines attached, run **Report a bug…** from the command
  palette, or `verde bug-report` in a terminal (it works when the app will not start). Both redact
  the logs, show you the draft, and file it only when you submit. See the
  [CLI reference](/docs/cli#bug-reports).
- [CLI reference](/docs/cli) and [Configuration & state](/docs/config) for the full programmatic surface.
- [Provider setup](/docs/providers) for provider-specific setup and authentication.
