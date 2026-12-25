# Files, appearance, and app lock (I-09)

File citations and diff “Open file” links open a native sheet. Relative paths
resolve against the selected workspace; the core and host still enforce path,
authorization, and TLS policy. PDFKit displays PDFs and host-converted Office
previews. Images are downsampled to a 4096-pixel edge and support pinch zoom.
Markdown uses the core parser, with a Source switch; citation ranges select and
reveal UTF-16 text offsets. Text is UTF-8 only. Limits match Android: text 2 MiB,
images 16 MiB, PDF/Office 32 MiB. Unsupported types retain the host's error.

The platform executes `file_fetch` through the same URLSession origin/pin,
redirect, cookie, and cache restrictions as other HTTP effects. File bodies stay
outside core JSON and storage. The core receives only status/failure. In-flight
requests are bounded by the core; completed buffers are capped at four / 64 MiB,
consumed once, and dropped after cancellation or host shutdown. A dismissed
viewer marks its pending result unwanted.

Share/Open in is explicit: it writes a protected, backup-excluded temporary
copy, uses the system share sheet, and removes the copy on dismissal. Sign-out
closes the viewer and removes its copy. Startup removes copies left by a crash.
The recipient chosen in the share sheet owns any exported copy.

## Downloads

The core decides what to request, resume and retry (`core-api.md` §13);
`DownloadExecutor` moves the bytes. Closing the file screen doesn't stop a
download. `DownloadCenter` hands saved downloads to a host's core once it is
paired, and `DownloadBanner` shows them on the file's own screen.

- `app` transfers are one stream over verde's own pinned connection; they pause
  when verde leaves the foreground. `system` transfers are slices of 8 MiB or
  more, one background `URLSession` task each, and go on without verde. Slices
  arrive in any order; each is written at its own place, flushed, and only then
  recorded as saved.
- Background sessions ask the app's delegate about every new TLS connection; iOS
  wakes verde for that. Host, origin and pin are therefore saved per session,
  readable while the phone is locked. Without a saved pin, or with a wrong one,
  the challenge is refused. A file counts only if the session's pin was really
  checked and the response came from the pinned origin.
- Background sessions follow redirects without asking. Another TLS server fails
  the pin check. A redirect to plain HTTP is stopped only by App Transport
  Security, which may allow `.local` and unqualified names; the pass would then
  leave unencrypted, while the bytes that come back are thrown away. Only the
  pinned host itself could send such a redirect, and the gateway sends none.
- iOS's downloader gets a pass for one version of one file, valid for one hour, in a
  header. A request holding the access token is refused before a task exists.
  verde never saves or logs a pass, but iOS itself probably keeps a waiting task's
  request, headers included, in its own storage until the task ends.
- verde's record holds the file's path, size and version, the saved slices, iOS's
  task numbers and, of a finished slice, only the response headers the core judges.
- A slice gets no byte until it is its turn; the core's 30-second limit is only for
  `app`. verde asks iOS for 65 minutes of patience, but iOS may drop a waiting
  request after about one. The simulator does, and was seen to send it again by
  itself, without reporting anything. In case iOS gives the slice up and reports a
  timeout, the core asks for it again, and that never counts against the download.
- Should iOS give slices up with verde suspended, they are gone until it wakes verde,
  which it does once no transfer of the session is left. If verde's process still
  runs, the core asks for them again at once; iOS may delay transfers that begin in
  the background. If iOS had ended the process, they wait until verde is opened. No
  saved slice is lost either way.
- `DownloadLog` writes one line when a slice's transfer begins and one when it ends:
  the end of the session's name, iOS's task number, the byte range, bytes received,
  HTTP status and error code. Never a URL, file name, host or pass.
- iOS may repeat a broken transfer by itself. A slice is saved only if its length is
  exact and the response is still the one the core accepted.
- iOS may relaunch verde in the background just to report slices. Hosts load only
  with verde's window, so until then `DownloadExecutor` saves a slice without the
  core, and only if place, size and version are exactly those recorded. When that
  completes the file, the user is told. Failures wait until verde is opened.
- Partial files are in Application Support, outside backups, protected with
  `completeUntilFirstUserAuthentication`: verde is woken while the phone is locked
  and must then open and extend existing files, which `complete` forbids and
  `completeUnlessOpen` allows only for files already open.
- A finished file stays private until it is shared or saved, deleted by the user,
  or seven days old. If nobody is looking at its screen, a notification leads back
  to it (only if notifications are already allowed; no file name while app lock is on).
- Signing out, removing a host, a revoked pairing or a changed identity deletes
  its downloads and ends its transfers.

## Settings

Settings is in the workspace drawer. Appearance offers System (default), Light, Dark, or Host theme.
System follows the phone’s appearance, and the choice is saved on the phone. Host mode uses authenticated `/api/theme` through a
64 KiB core fetch; native clients never obtain the bearer. Color fields are
validated hex RGBA values. Missing/invalid themes fall back to Verde dark.
Reduce Motion suppresses pulse/drawer/transcript jump animations; an optional
host `reduced_motion` flag is honored if supplied (the current endpoint supplies
colors but no motion flag).

App lock is off by default. Enabling or disabling requires device-owner
authentication (Face ID, Touch ID, or passcode), and settings live in the existing
ThisDeviceOnly Keychain. Cold launch locks immediately when enabled. Background
time uses a monotonic clock, with immediate / 1 / 5 / 15 minute options; inactive
system prompts do not count as background time. Failed storage reads fail closed
with Retry. Failed writes retain the previous settings. A separate scene window
covers presented sheets as well as the root, including app-switcher snapshots;
privacy covering defaults on. Host activity pauses while locked so hidden chats
do not clear attention. Push actions still need their own I-10 authentication.

Simulator unit tests use injected authentication/storage and bounded transport
fixtures, not a live host. The default mise build remains unsigned. Real
Keychain/UI review on a simulator needs a local ad-hoc signing override;
physical devices need an Apple Development identity and registered iPhone.
