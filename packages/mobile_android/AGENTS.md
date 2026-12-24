# Android app

Follow [root rules](../../AGENTS.md), the [mobile plan](../../docs/mobile-app-plan.md)
and [core rules](../client_core/AGENTS.md) when changing the native bridge.

- Kotlin, Jetpack Compose, Material 3; min SDK 29; application ID `dev.verdeai.app`.
- Thin native UI over the sans-IO Zig core. No agents, providers, PTYs or workspace
  files on the phone. No desktop-mirror RPCs.
- JNI uses `dev.verdeai.core.Native`, `System.loadLibrary("verde_client")`, and
  `@JvmStatic external fun` declarations. Never hide native load failures.
- Run `mise run mobile-android-build` and `mise run mobile-android-test` from the
  repo root. Lease `build` for the Zig builds. Generated `.so` files belong under
  `app/build/generated/jniLibs`, never in source control.
- Test with fixtures and Robolectric; JNI requires an emulator or device.

## Security contract (plan §7)

- The device credential exists only in secure storage (Android Keystore-backed
  encryption); no cloud backup. Keep `android:allowBackup="false"`.
- Tokens are held in memory only.
- Nothing sensitive in logs, crash reports, URLs or analytics (including
  credentials, pair codes, message content and clipboard contents).
- TOFU-pin the host's TLS key on first pair, with a clear re-trust flow.
  Tailscale certificates rotate, so pin the key or issuer, not the leaf.
- No owner token entry at all. No cleartext traffic.

## Lifecycle contract

- Foreground: refresh token if needed, mint ticket, open WS, catch up from the
  cursor, resume tails. Returning within the core's background grace resumes
  the held connection with no reconnect.
- Background: the core holds a ready connection for up to 30 s (no new
  connections, refreshes or tickets), then closes the WS and stops polling;
  push takes over. No foreground service for this. A Live call is the
  exception: it keeps the WS up from a microphone foreground service
  (`LiveCallService`) until the call ends or verde is swiped away.
- File downloads (`DownloadCenter`, `DownloadFiles`): the core decides about
  resuming and failing (`core-api.md` §13), the app moves the bytes. One
  connection per download. They belong to the application, not to the file
  screen, and everything needed to resume is on disk before it is needed,
  because Stop in the system's Task Manager kills the process without a word.
  Such a download comes back as stopped and waits for Retry.
- On Android 14+ a user-initiated data transfer job (`DownloadJobService`)
  keeps the host connection up while downloads run. Schedule it only from a tap
  on Download or Retry with verde in front (an Android and Play rule); a
  download that goes on by itself runs without one. Before Android 14, and
  whenever the job isn't allowed, a download pauses in the background and
  continues when verde is opened. Android 15 itself closes an app's
  connections about five seconds after it left the screen, unless a job runs.
  No foreground service type and no WorkManager for downloads.
- The picked document may be a file the user already had (the picker offers to
  overwrite). Delete it only while its size is known to be 0, no first byte can
  be read and no other download uses it; after a failed copy, empty it first.
- Forget a host's downloads only when the host is gone or its pairing is over
  (`GONE`, `repair_required` included), never because it couldn't be opened.
  Keep following that host: pairing again keeps its core.
- A download's result is shown by its file's screen while that is `RESUMED`,
  otherwise by a notification, otherwise by a toast at the next return. With
  app lock on, or not loaded yet, neither notification nor toast names the file.
- A download's job makes the core count as foreground after verde is left. A
  screen that marks something as seen must follow its own lifecycle
  (`ChatVisibility`), not the core's.
- Network change: reconnect with the core's jittered backoff (it also ends a
  background hold).
- Connection UI: show nothing until the host's `connection_notice`; then a slim,
  non-error "Reconnecting…" line over the content (never a list item or a
  loading state that replaces it). Red banners only for `connection` `failed`,
  `reconnecting` (lasting loss) or offline, and for repair/trust/update.
