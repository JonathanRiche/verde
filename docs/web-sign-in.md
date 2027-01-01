# Web sign-in by approval

Status: contract for the implementation. Builds on
[Remote access and pairing](remote-access-and-pairing.md).

`/login` no longer needs the host token. The browser asks, a person approves on
a device that already has access, and the browser gets a session of its own.
The host token stays available under **Advanced**.

## What an approved browser is

A **paired device of kind `browser`**, never an owner session. It uses the same
grants, scopes, access limit, private-chat rules and per-request daemon check
as a phone, so nothing new can be reached by approving one. Four things differ:

- it expires: 8 hours, or 30 days when **Keep this browser signed in** was
  chosen in the browser and left on by the person who approved;
- it can't approve other sign-ins, nor report itself as a phone;
- its credential is good for its session cookie only: `/auth/access-token`
  refuses it (the daemon names its `kind`);
- it ends when the phone that approved it is removed.

What only the owner may do (remote desktop, saved connections to other
computers, Verde's own settings, the list of paired devices) still needs the
host token. So does a browser that doesn't come through Tailscale.

## Flow

1. `/login` → **Approve in Verde** → `POST /auth/signin/request`.
   Accepted only through Tailscale Serve with exactly one user identity, like
   approval pairing. Anywhere else the page shows the token form.
2. The gateway makes the request ID and a 32-byte browser secret. The secret
   goes only into the cookie `verde_signin` (`HttpOnly; Secure;
   SameSite=Strict; Path=/auth/signin`); the daemon keeps its SHA-256.
3. The page shows a four-character code. The host's desktop app and phones with
   full access show browser, address, Tailscale identity, host and that code.
4. The person approves or denies. Approve mints the ordinary single-use pairing
   grant.
5. The page polls `POST /auth/signin/status`. The gateway, not the page's
   script, exchanges the grant and sets the session cookie. No secret is in a
   response body, URL or log.
6. A kept browser also gets the cookie `verde_browser` (`HttpOnly; Secure;
   SameSite=Strict; Path=/auth`) with its device credential. `/login` and an
   open page whose session ended trade it for a new session at
   `POST /auth/signin/resume`; the daemon decides each time.
7. `POST /auth/signout` ends the session and, for an approved browser, the
   device. When the daemon can't be asked it answers 503 and changes nothing.
   Removing the browser in Verde does the same from the other side. A new
   sign-in ends what the same browser was before.

A request lives for 3 minutes, is answered once and is delivered once, to the
browser secret and Tailscale identity that made it. Its address may change
meanwhile. The page asks once more when the time is up, and checks whether it is
signed in before it says that it isn't.

### Ways to reach the approval

| Way | How |
| --- | --- |
| Prompt | desktop dialog; phone sheet when Verde is open; push otherwise |
| Same phone | **Open Verde** link `verde://signin?runtime_id=…&request_id=…` |
| QR | the same link, scanned with the phone's camera or Verde's scanner |
| Code | Verde → Settings → Manage devices → Browser sign-in lists what waits, each with its code |

The link names a request. It carries no secret and approves nothing: the app
fetches the request over its own paired connection and asks.

## RPC

For approvers. Refused for agents (marks, tools, commands, autonomy, remembered
answers), for any process that is an agent, a command or hides, also when it
writes what the gateway would, for browsers, for owner web sessions, for
computers and for devices without full access. Not in the MCP, CLI,
live-control or remote-host allow lists.

A device is a phone when it reported Android or iOS (`device.client_info.v1`)
and wasn't introduced as a computer.

- `access.signin.list` `{access_protocol_version}` →
  `{access_protocol_version, now_ms, host, requests: [SignInRecord], browsers: [TrustedBrowser]}`
  - `SignInRecord`: `request_id, browser, requester_login, requester_name?,
    requester_address, origin, match_code, remember, created_at_ms, expires_at_ms`
  - `TrustedBrowser`: `device_id, label, preset?, created_at_ms,
    last_used_at_ms?, expires_at_ms, approved_by?`
- `access.signin.decide` `{access_protocol_version, request_id, match_code,
  allow, remember, preset}` → `{access_protocol_version, request_id, status}`.
  `match_code` must be the shown one. `remember` can only turn off what the
  browser asked for. `preset` is `full`, `chat` or `monitor`.
  Errors: `unknown_sign_in`, `sign_in_not_pending`, `sign_in_code_mismatch`,
  `access_denied`.
- `access.signin.revoke` `{access_protocol_version, device_id}` →
  `{access_protocol_version, revoked, device_id}`. Browsers only.

Gateway only: `daemon.access.signin.submit`, `.poll`, `.cancel`. The daemon
knows its gateway by the folder both programs run from. A `verde-web` from
another folder is refused, and the page says so (`gateway_not_recognized`).

`core.changes` publishes topic `notification`, resource
`access.signin.requests`, whenever a request or browser changes. Capability:
`access.signin.v1`.

Push: kind `sign_in`, field `sign_in_request_id`, sent only to devices that may
approve. It offers **Open** only, never Approve, and says nothing the lock
screen shouldn't: no code, address or identity.

## Needs you

A sign-in shows in Needs you as a row of its own kind, read from
`access.signin.list`. It is **not** a `companion.decision`: it never enters the
decision store, `list_decisions` or a companion's prompt, has no "Let … decide"
and no remembered choice, and opens the approval sheet instead of answering in
place. Count it while pending.

## Limits

Five requests per address in five minutes, then five minutes' pause; two
waiting per identity, eight in total. A new request from the same browser
replaces its old one. A browser has at most three sessions, for tabs that come
back together, and is one client of the daemon.

The desktop prompt takes no answer in the first half second after a request
appears, and forgets what was chosen or focused for the one before it.

## Known limits

- Verde tells agents and commands from the app by their processes
  (`caller_check.zig`). Where the system can't say which process asks, one that
  leaves out every agent mark looks like the desktop app. The same boundary
  holds for approval pairing. What runs as the user can read the host token.
- That a device is a phone is what its app says. Someone who holds the
  credential of a paired computer with full access could say so too.
- A daemon from before this feature doesn't know the end date: after a
  downgrade, remove browsers in Settings → Paired devices. They come under their date
  again after the next upgrade.
