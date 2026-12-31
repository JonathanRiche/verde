# iOS app

Follow the [root rules](../../AGENTS.md), [mobile plan](../../docs/mobile-app-plan.md)
and [core toolchain](../client_core/docs/ios-toolchain.md).

- SwiftUI, iOS 17+, bundle ID `dev.verdeai.app`. `project.yml` is the source
  of truth; never commit generated Xcode projects, plists or build outputs.
- Edit on Linux, commit and push; run builds on the Mac only through
  `ssh mac 'export TERM=xterm-256color GIT_PAGER=cat; cd ~/development/verde && git pull --ff-only && mise run mobile-ios-build'`
  and the same command with `mobile-ios-test`. Both tasks build the core and
  generate the project. Tests create and delete their own simulator.
- Local Xcode is 16.2 (iOS 18.2 SDK); Swift must also compile on newer CI
  SDKs. Use iOS 17-compatible APIs; avoid deprecated APIs and SDK paths.
  Verification is simulator-only and needs no development team: `mobile-ios-build`
  ad-hoc signs so the app's Keychain works in a simulator; `mobile-ios-test` is unsigned.
  Store signing and CI belong to I-12. Mobile versions are independent of desktop.
- Link the static `VerdeClient.xcframework`; do not embed it. Its module map
  supplies `import VerdeClient`. Respect C ownership (`vc_version` is static).
- Keep protocol/state logic in the sans-IO core; Swift owns UI and effects.
  Translate the finished Android screen for subsequent screen tasks.
  Never use desktop-mirror RPCs or run agents/providers on the phone.
- Device credentials live only in Keychain with
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synced or backed up.
  Access tokens stay in memory. No owner-token entry.
- Never put credentials, pair codes, tokens, content or clipboard data in logs,
  crash reports, URLs or analytics. TOFU-pin the host TLS key (or issuer), not
  a rotating leaf certificate, with an explicit re-trust flow.
- Foreground refreshes auth, opens a ticketed socket and catches up. Returning
  within the core's background grace resumes the held connection with no
  reconnect. Background: the core holds a ready connection for up to 30 s (no
  new connections, refreshes or tickets), then closes the socket and stops
  polling; push takes over. A `verde-grace` `beginBackgroundTask` keeps the app
  running for that hold; it ends on return, after 30 s or on expiration, and
  the last two first send `background` with `grace_ms: 0` so the socket closes
  before iOS suspends the app. A Live call is the exception (background audio
  keeps the call and its host connection up; closing verde ends it).
  Network changes use core backoff (they also end a hold).
- Connection UI: show nothing until the host's `connection_notice`; then a slim,
  non-error "Reconnecting…" capsule over the top of the content (never a list
  row or a loading state that replaces it). Red banners only for `connection`
  `failed`, `reconnecting` (lasting loss) or offline, and for repair, trust or
  update.
- Push uses native APNs, no Firebase SDK and no App Group. Only the core's
  `vc/1/<host>/push` key records go to the shared Keychain access group
  `$(AppIdentifierPrefix)dev.verdeai.app.shared` (`SharedKeychain`), with app lock's
  on/off (`privacyAccount`), which makes notifications generic; every other
  record stays in the app's default group. The extension gets that group and
  nothing else (no `aps-environment`). `aps-environment` is development for
  Debug and production for Release, and `VerdeAPSEnvironment` keeps the relay
  environment in step. An empty `VERDE_PUSH_RELAY_URL` turns registration off.
  Ask for notification permission after a pair or from Settings, never at
  launch. APNs tokens, `send_token`s, keys and decrypted content are never logged.
- Tests use temporary state and finite deadlines, never a live host or provider.
- Running `mobile-ios.yml` on master without inputs reaches people outside the team: after the
  internal upload it submits the build for beta review and adds it to the external TestFlight
  "Public Beta" group (`ios-public-beta.yml`, `scripts/public_beta.py`). Clear open review findings
  and update `scripts/what_to_test.txt` first. For tests only, set any input. If the public step
  stops, fix the cause and run `ios-public-beta.yml` with that build number; never upload again.
