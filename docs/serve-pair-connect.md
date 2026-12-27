# Verde Serve, Pair, and Connect

## Quick start

For a private tailnet runtime, install the complete Verde package, sign in to
Tailscale on the server, then run:

```sh
verde-server serve --tailscale
```

This keeps `verde-web` on `127.0.0.1`, configures Tailscale Serve as the HTTPS
terminator, installs the Linux systemd-user or macOS launchd service, and
prints one self-contained import URL:

```text
verde://pair?host=https%3A%2F%2Fruntime.example.ts.net&grant_id=<32-hex>#code=<64-hex>
```

Open or paste that URL in Verde. The one-time code is in the fragment, never
the query or an HTTP request. Tailscale's background Serve mapping and Verde's
user service survive reboot. Verde refuses to replace an existing unrelated
Serve mapping.

If that node already serves another application on HTTPS 443, Verde stops
before changing Tailscale. Inspect the requested listener without mutating it:

```sh
verde-server tailscale doctor --json
```

Keep the existing application and give Verde a dedicated listener when the
tailnet permits that port:

```sh
verde-server serve --tailscale --tailscale-https-port 8443
```

The printed Pair link then contains the actual origin, for example
`host=https%3A%2F%2Fruntime.example.ts.net%3A8443`. The desktop must retain
that port for HTTPS and WSS. Running the command again is idempotent only when
the selected listener still contains the one exact root proxy to Verde. An
extra path, a different backend, or Funnel use is a collision.

With `--json`, a successful `serve --tailscale` prints no pairing grant. Its
last stdout line is `{"schema_version":1,"ok":true,"code":"remote_access_ready",
"origin":…,"https_port":…,"version":…,"root":…,"data_dir":…,"state_dir":…,
"release_file":…}` (child processes may print earlier lines). `service
uninstall --json` ends with `{"schema_version":1,"ok":true,
"code":"service_uninstalled","tailscale_cleanup":…}`. Other failures of either
command end with `{"schema_version":1,"ok":false,"code":…,"error":…,"message":…}`
where `code` is `tailscale_missing`, `tailscale_not_running`,
`tailscale_not_logged_in`, `unsupported_platform`, `busy`, `gateway_timeout`,
or `failed`.

`serve --tailscale --desktop [--data-dir PATH]` is the desktop Settings →
Remote access path. It exposes the desktop app's own data directory (default
`~/.local/share/verde/Native`, the daemon the app already runs) through one
loopback `verde-web` user service and installs no daemon unit, so paired
devices see the desktop's chats. It never starts a second gateway: a
`verde-web` service already serving that directory (for example a
hand-installed `verde-web-desktop.service`) is adopted with its unit name,
port and token file and replaced in place, and further services for the same
directory are disabled. If another program, a Verde gateway for a different
data directory, or a hand-started (non-service) gateway holds the port, it
stops before touching Tailscale or services and prints
`{"ok":false,"code":"gateway_port_in_use"|"gateway_unmanaged","gateway_port":…,"process":…}`.
A fresh install uses port 6783 and `<data root>/web/token`. Its release record
is `desktop-gateway.json` in the state directory; the desktop re-runs this
idempotent serve at startup when that record names a different version or
artifact root, or when nothing listens on the recorded gateway port (so a
stopped or killed gateway comes back with the app). The Linux unit uses
`Restart=always`, because a clean SIGTERM such as `pkill verde` is not a
failure to systemd; launchd's `KeepAlive` already does the same on macOS. `service uninstall --desktop` stops and removes only that
gateway service and Verde's own Serve mapping.

Collision JSON is a stable setup diagnostic. It has `schema_version: 1`,
`ok: false`, `code: "tailscale_serve_collision"`, the explicit occupied
`endpoint` (including `:443`), `requested_target`, the discoverable
`current_target` (or `null`), `handler_count`, `https_port`,
`safe_to_configure: false`, `suggested_https_port`, and
`recovery_choices`. Setup exits nonzero and performs no Serve mutation.
Operators may choose another port, retain the listener and use SSH recovery,
or manually remove only that exact listener after independently verifying its
ownership. Never use `tailscale serve reset` as Verde recovery; it would
remove unrelated configuration.

For hosted or self-hosted Connect, configure the deployment's control-plane
URL once (or export `VERDE_CONNECT_CONTROL_PLANE`) and run:

```sh
verde-server connect
```

The command opens or prints the OIDC device-authorization page, links the live
runtime using its HTTPS metadata and certificate SPKI, saves only non-secret
intent/public metadata, removes the provider bearer after linking, and offers
background service installation. This open-source slice needs an existing
externally reachable HTTPS endpoint: normally the saved Tailscale origin, or
an advanced `--descriptor-file` supplied by the endpoint operator. It does not
bundle a managed relay or tunnel. On a headless host use `--headless`; the OIDC
provider must advertise RFC 8628 device authorization.

External requirements are limited to a logged-in Tailscale client for the
tailnet flow, or a configured Connect control plane, OIDC provider, and HTTPS
domain/endpoint provider for Connect.

Tailscale Serve mutation is supported on Linux through the LocalAPI Unix
socket and on macOS through either that socket or Tailscale's authenticated
localhost safe-socket endpoint. The macOS credential is used only to build the
single LocalAPI request and its buffers are cleared immediately afterward; it
is never logged or saved. Windows Serve mutation fails closed before invoking
`tailscale debug local-creds`, because the Windows form starts a persistent
proxy instead of returning connection credentials. Serve setup and uninstall
also serialize on an OS-released lock in Verde's state directory, covering the
local ownership intent, Tailscale mutation, service lifecycle, and rollback as
one administrator transaction.

Status: product and protocol contract with the first complete account-free
Serve/Pair network-authentication slice implemented. The open-source boundary includes account-free
Serve/Pair and a runnable self-hostable Connect reference control plane. A
private Verde Cloud deployment may operate and extend that reference service,
but it is not required.

Store-backed runtimes now advertise `access.pair.v1` and
`access.pair.idempotent.v1`. The implementation has
frozen scope names, strict/redacting DTOs, and durable
identity-bound tables for one-time grants and revocable device verifiers. The
owner-only `verde-daemon pair ...` and `verde-daemon device ...` administrator
commands create/list/revoke those records through the private daemon endpoint;
their one-time secret output is explicit and cleared from staging buffers.
The loopback gateway implements rate-limited HTTP exchange, 15-minute scoped
access tokens, 30-second one-use WebSocket tickets, current device-revocation
checks, and one fail-closed scope policy shared by HTTP and WebSocket RPCs.
Each device has at most one live access token and one unconsumed WebSocket
ticket: issuing a replacement atomically invalidates the prior credential
without consuming another device's bounded slot. A durable authorization
rejection also clears that device's in-memory tokens and tickets.
Direct private HTTPS is implemented for Tailscale Serve. The server prints one
`verde://pair` import URL containing the HTTPS origin and grant ID in the query
and the one-time code only in the fragment. Opening or pasting it in the native
desktop stages the direct profile, exchanges the grant over verified HTTPS,
shows the returned runtime/instance identity for explicit confirmation, and
then keeps only a credential reference in the profile (device credential in
the OS Secret Service when available, otherwise process memory with a visible
"pair again after relaunch" warning). SSH-forwarded Pair remains an advanced
and recovery path.

## Three separate concerns

Remote access is easier to reason about when launch, authorization, and access
are not treated as one transport:

- **Serve** starts and supervises one Verde runtime. The runtime owns the
  daemon, network gateway, repositories, providers, chat turns, attachments,
  and PTYs.
- **Pair** authorizes a device to use a directly reachable runtime and requires
  no Verde account. The normal implemented path is Tailscale Serve terminating
  HTTPS in front of the loopback-only gateway; SSH forwarding remains available.
- **Connect** optionally links a runtime to a compatible control plane, either
  self-hosted or operated by Verde Cloud. It makes an already reachable
  HTTPS/WSS runtime discoverable to the same signed-in account and bootstraps
  access to it. It does not create a second execution protocol or provide NAT
  traversal.

The desktop connection manager normalizes every access method into one
authenticated runtime endpoint:

```text
saved runtime
    -> connection resolver (Local | SSH | direct HTTPS | Connect endpoint)
    -> authenticated HTTP/WSS endpoint
    -> Verde daemon protocol
```

SSH remains a launch/access helper and a recovery path. It is not a separate
kind of workspace, thread, provider, or daemon.

## User-facing server CLI

The dependency-light `verde-server` command is implemented as a thin
administrator and supervisor over the existing `verde-daemon` and `verde-web`
artifacts. It preserves their trust boundaries rather than introducing another
server implementation.

Implemented account-free commands:

```text
verde-server init
verde-server serve [--tailscale] [--tailscale-https-port PORT]
verde-server status [--json]
verde-server tailscale doctor|status [--tailscale-https-port PORT] [--json]
verde-server pair create [--expires 10m] [--label TEXT] [--json]
verde-server pair list [--json]
verde-server pair revoke --id ID
verde-server device list [--json]
verde-server device revoke --id ID
verde-server service install|status|update|uninstall
verde-server connect [--headless] [--install-service]
verde-server connect status|unlink|logout
```

`verde-server serve` foreground-supervises `verde-daemon` and `verde-web` for
interactive use and containers. Installed system services may continue to run
the two processes as separate units. The command reports their exact data,
log, and endpoint locations and never daemonizes an untracked child.

The existing lower-level commands remain supported for administrators and
debugging. `verde-daemon serve` continues to mean only the private session
daemon; changing it to expose a network listener would break the existing
security boundary.

The current owner-only lower-level Pair administration surface is:

```text
verde-daemon pair create [--expires 10m] [--label TEXT] [--scope SCOPE]... [--json]
verde-daemon pair list [--json]
verde-daemon pair revoke --id ID [--json]
verde-daemon device list [--json]
verde-daemon device revoke --id ID [--json]
```

These commands require a running daemon and accept `--data-dir PATH`. They
operate only through its private local transport and are blocked by
`verde-web`'s generic forwarding surfaces. Omitting `--scope` selects the
documented single-user default scope set. `pair create` prints the grant secret
exactly once; `--json` is also an explicit secret-bearing output mode.

The owner-only daemon Connect lifecycle is implemented through:

```text
verde-daemon connect login --control-plane URL --credential-file PATH
verde-daemon connect link --descriptor-file PATH
verde-daemon connect status [--json]
verde-daemon connect unlink [--json]
verde-daemon connect logout [--json]
```

`login` stores authorization for the selected control plane without exposing
the runtime. `link` enables the desired linked state; `unlink` disables
exposure while retaining authorization; `logout` also removes that
authorization. The desktop implements control-plane discovery, OIDC PKCE
sign-in, runtime inventory, selection, and endpoint pinning UI. The open-source
reference service, v1 contract, self-host guide, runtime link lifecycle, and
external endpoint adapter are runnable now.

`verde-server connect`, `connect status`, `connect unlink`, and `connect
logout` wrap this lifecycle. `--control-plane`, `--descriptor-file`, and
`--credential-file` remain advanced/testing overrides; the normal command has
no required flags. No private managed-cloud implementation is bundled.

## Advanced and manual deployment

## Direct pairing flow

Pairing replaces repeated entry of the whole-runtime administrator token with
a narrowly scoped, revocable device relationship.

1. The operator runs `verde-daemon pair create` locally on the runtime, or
   `verde-server pair create` as a convenience wrapper over the same
   daemon-owned operation.
2. The runtime creates a cryptographically random, single-use grant with a
   short expiry and stores only its verifier.
3. The command prints the grant once. URL/QR output is opt-in because terminals,
   screenshots, shell capture, and OS URL dispatch can retain the secret.
4. The normal Tailscale command prints a self-contained `verde://pair` URL.
   Opening or pasting it in the desktop imports the HTTPS endpoint, grant ID,
   and fragment-only code in one action. The code staging buffer is wiped as
   soon as exchange starts. Manual grant fields and SSH forwarding remain an
   advanced fallback.
5. The runtime consumes the grant exactly once and creates a durable device
   record with explicit scopes.
6. The client safeguards the returned device credential. The desktop stores it
   in the OS credential store (Linux Secret Service) and keeps only a
   credential reference in the runtime profile; without a usable store it is
   memory-only and the settings row says so.
7. Later sessions use the device credential to obtain short-lived access and
   WebSocket credentials. The original pairing grant is never reused.

Grant consumption and device creation are one atomic operation. Clients may
include an optional `client_nonce` in the JSON body of `POST /auth/pair/exchange`:
a cryptographically random 32-character lowercase hexadecimal value generated
once per pairing attempt. Retain the nonce and grant secret until the response
is safely received. On hosts advertising `access.pair.idempotent.v1`, retrying
with the same grant secret and nonce before the original grant expiry returns
the same device ID, credential, and scopes, even after a daemon restart. The
original device label is retained. Concurrent exchanges are serialized.

The runtime stores only a domain-separated nonce hash and device credential
verifier; it reconstructs the credential using HMAC-SHA256 keyed by the supplied
grant secret and bound to the grant ID, device ID, and nonce. It never stores
the raw nonce or recoverable device credential. A different or omitted nonce,
an incorrect grant secret, an expired grant (including its exact expiry time),
or a revoked device fails closed. Retrying never creates a second device or
extends the grant TTL. Exchanges without a nonce retain the original one-time
semantics: a lost response requires revoking the orphaned device and creating
a new grant. After successful pairing, discard the grant secret and nonce.

A browser-oriented pairing link may carry the one-time grant only in the URL
fragment so the page origin does not receive it in an HTTP request. That is a
narrow exception, not a claim that fragments are generally secret: browser
history, OS URL dispatch, screenshots, and extensions may still expose them.
The grant must never appear in server logs, analytics, query parameters,
process arguments, or ordinary config. The native connection string should be
imported directly without launching an external browser when possible.

The implemented direct pairing contract supports administrator-approved scopes
appropriate to a single-user runtime:

```text
runtime:read
chat:read chat:write
terminal:read terminal:write
repository:read repository:write
process:read process:write
device:read device:write
```

Pairing and device records are runtime-owned durable data. They are keyed to
the runtime/instance identity pair and cannot silently survive restoration
onto a mismatched runtime identity. Store only hashes/verifiers or public keys,
never returned bearer material.

## HTTP and WebSocket authentication

Long-lived credentials are sent only in authenticated HTTP headers over an
approved transport. They are never placed in a WebSocket URL or ordinary
structured request log. Secret-bearing DTO fields redact themselves during
generic JSON serialization. The HTTP adapter deliberately writes only the
exact secret-bearing response field and clears request, response, and IPC
staging buffers after use.

The implemented loopback connection bootstrap is:

```text
`Authorization: VerdeDevice <device-id>.<device-credential>`
    -> POST /auth/access-token
    -> 15-minute scoped runtime access token
    -> POST /auth/websocket-ticket
    -> single-use 30-second WebSocket ticket
    -> WSS through direct verified HTTPS, or WS through the advanced SSH
       loopback tunnel, with
       `Sec-WebSocket-Protocol: verde.v1,
       verde.ticket.<one-time-ticket>`
```

Every daemon RPC still checks its own scope and expected runtime/instance
target. A WebSocket ticket authenticates the transport; it is not blanket
authorization for every method.

Paired WebSockets require `runtime:read`, `chat:read`, `terminal:read`, and
`repository:read` because the initial hello plus snapshot/change feed projects
all four categories. The gateway revalidates expiry and current device status
before every received RPC and before and after each bounded change poll, so an
expired token or revoked device closes an existing socket without waiting for
reconnect. Individual RPCs still require their exact read/write scope; unknown,
lease, daemon-lifecycle, and private access methods fail
closed. Specialized `/api/*` routes use the same scope checks.

Pair exchange, failed device authentication, and failed access-token/ticket
bootstrap are independently rate-limited by bounded client tables. A valid
credential clears only its own non-blocked bucket. In the current
SSH-to-loopback topology client addresses can collapse to the loopback peer, so
this is intentionally a runtime-wide abuse bound. A future approved TLS adapter
must supply a trusted, normalized client key without accepting arbitrary
forwarded headers.

Device authentication returns only the requested scope subset after proving it
is authorized. The token issuer never receives the device's broader scope mask
as its grant input, so asking for `runtime:read` cannot accidentally mint a
token containing write scopes.

The two private daemon bridge requests that carry a pairing token or device
credential use narrow explicit encoders and immediately clear their transient
wire buffers. Generic DTO serialization remains redacted and cannot reveal a
secret accidentally.

Version-1 security requests require the exact protocol version, reject unknown
JSON fields and duplicate fields, validate canonical lowercase identifiers,
and reject unknown or duplicate scopes. Compatibility defaults are not used on
authentication inputs.

For the first account-free release, a high-entropy per-device secret stored as
a verifier is acceptable over the approved encrypted SSH/TLS transport. The
desktop keeps the credential in the OS credential store by reference;
non-desktop Pair clients must protect the returned credential explicitly. The
wire contract leaves room for proof-of-possession device keys so a later
control-plane grant can be bound to the same device identity without changing
the daemon protocol.

## Direct endpoints

The current Pair network paths support Tailscale Serve terminating HTTPS in
front of the loopback gateway and the existing SSH-to-loopback recovery path.
The direct desktop transport performs normal CA/hostname verification and
pins the returned Verde runtime/instance identity before execution.

Plain public HTTP/WS is never supported. `verde-web` still refuses non-loopback
binds. Trusted proxy mode accepts one exact configured HTTPS origin and
requires unique normalized forwarded proto, host, and client-IP headers; the
Tailscale CLI supplies that origin while Tailscale owns TLS.

## Open control-plane contract

Connect is an optional open interface, not shorthand for Verde Cloud. The
open-source milestone includes a self-hostable reference service whose
operator supplies an identity provider and an endpoint provider. A private
Verde Cloud deployment may compose the same service with subscriptions,
organization policy, fleet provisioning, managed infrastructure, and private
operational integrations. Those additions must not become requirements for a
compatible desktop or runtime, and Verde Cloud must use the shared grant
issuer and validation contract rather than reimplementing grant cryptography.

The repository now contains a runnable Bun/PostgreSQL reference service at
`packages/connect_control_plane/`, including migration and server entrypoints,
a Dockerfile/Compose package, operator guidance, and a provider-neutral
external endpoint adapter. Canonical language-neutral artifact locations are:

- `specs/control-plane/v1/openapi.yaml` for the public HTTP service;
- `specs/control-plane/v1/schemas/*.schema.json` for language-neutral link,
  descriptor, bootstrap, revocation, audit, discovery, and endpoint-adapter
  messages; and
- `specs/control-plane/v1/test-vectors/*.json` for signature, expiry,
  audience, scope, key-rotation, and replay conformance.

The schemas and generated JWS/JWE/JCS conformance vectors are checked by the
reference package. Breaking wire changes use a new major contract directory;
signed messages never gain compatibility defaults or ambiguous field aliases.
The bundled production adapter validates an endpoint managed by the operator;
the noop adapter is test-only, and no managed tunnel or connector binary is
bundled.

At this implementation checkpoint, `bun run check` passes formatting,
TypeScript, 26 unit/security tests, and the Bun build. Key generation and
`docker compose config --quiet` also pass. The PostgreSQL concurrency suite is
present but was skipped because no `TEST_DATABASE_URL` was available and the
Docker socket was not accessible; the container image itself was therefore not
built in this environment.

The normalized version-1 service sequence is:

1. **OIDC principal.** The deployment publishes its configured control-plane
   and OIDC issuers. OIDC discovery must match the configured issuer exactly;
   issuer aliases are rejected, and the discovered `jwks_uri` must use HTTPS.
   Principal identity is the `(issuer, subject)` pair, never an email address.
   Interactive public clients use authorization code with PKCE and a loopback
   redirect where supported. Headless authorization is advertised only when
   the upstream provider publishes an RFC 8628 device authorization endpoint;
   the reference service does not claim to be an authorization broker or
   invent a custom out-of-band code flow.
2. **Runtime link challenge and proof.** An authenticated principal requests a
   unique, short-lived challenge. The runtime signs a proof binding the exact
   control-plane audience, principal, runtime and instance identities, runtime
   Ed25519 signing key, X25519 encryption key, challenge ID, nonce, expiry, and
   both JWK thumbprints. The control plane atomically consumes the challenge
   and records the principal/runtime link.
3. **Inventory and descriptor.** The principal can list only linked runtimes
   and obtain a normalized descriptor containing runtime identity, protocol
   metadata, HTTPS/WSS endpoint, and TLS identity material. Tunnel-provider
   account IDs and provider-specific endpoint state never enter this public
   descriptor.
4. **Scoped bootstrap request and response.** An authenticated device requests
   a bootstrap for one linked runtime and an explicit scope set. The request
   binds the principal, device key, runtime and instance, audience, client
   nonce, request ID, and expiry. The response carries a short-lived signed
   grant with an immutable grant ID and the approved scope subset. The runtime
   validates the configured control-plane issuer, signature, key ID, audience,
   identities, nonce, times, and scopes, then atomically records one-time
   consumption before minting runtime-local access. A grant is not a reusable
   runtime access token.
5. **Unlink and revoke.** Unlinking is idempotent, disables new bootstrap
   issuance, and removes endpoint publication without deleting runtime data.
   Grants, link credentials, device associations, and signer keys have explicit
   immutable IDs and revocation paths. Issuance and exchange check current
   revocation state; short expiries bound an offline runtime's exposure.

Control-plane signer discovery is separate from upstream OIDC discovery. It
publishes the exact grant issuer, supported contract version and algorithms,
and an HTTPS JWKS location. Runtimes pin the configured issuer and fail closed
on an unknown key ID, invalid signature, issuer/audience mismatch, expired or
not-yet-valid grant, reused grant ID, or reused request nonce. Key rotation
retains verification keys only for the bounded lifetime of grants already
issued under them.

Every security transition produces a structured audit event: OIDC login,
challenge issue/consume/failure, link/unlink, endpoint provision/rotation,
bootstrap issue/consume/reject, revocation, and signer rotation. Events include
stable actor, runtime, device, link, grant, request, and correlation IDs plus
outcome and timestamp. They never include bearer values, signed grant bodies,
provider credentials, endpoint-provider secrets, prompt content, terminal
bytes, or file data. The reference service must expose an operator-owned audit
sink/export path without making a Verde-operated telemetry service mandatory.

## External endpoint adapter

The reference control plane has a provider-neutral adapter for validating and
publishing an HTTPS/WSS endpoint that the operator already manages. The
adapter returns a normalized descriptor; provider-specific state stays behind
the adapter and outside the desktop/runtime protocol. The bundled production
adapter only validates an endpoint that already exists; it does not establish
network reachability for the runtime.

An operator can extend this boundary for infrastructure it controls, but any
provider credentials remain control-plane-only secrets and must never appear
in process arguments, logs, public descriptors, or desktop responses. That is
an external deployment integration, not functionality bundled with
`verde-server connect`.

## Connect flow

The optional Connect path adds account discovery and bootstrap while
preserving the runtime as the execution and credential authority:

1. The desktop and runtime select a compatible control-plane URL, validate its
   discovery metadata, and authenticate through the deployment's generic OIDC
   configuration.
2. `connect link` creates durable local intent, obtains a one-time link
   challenge, and submits the runtime's signed proof.
3. The control plane records the principal/runtime link and publishes the
   normalized, externally reachable HTTPS/WSS descriptor supplied by the
   runtime/operator.
4. A signed-in desktop discovers its runtime inventory and selects a normalized
   descriptor without learning tunnel-provider state.
5. The desktop sends a scoped bootstrap request. The control plane authorizes
   it and returns a signed, short-lived, replay-protected grant.
6. The runtime validates and atomically consumes that grant, intersects its
   scopes with runtime-local policy, and mints one-time runtime bootstrap
   material for the requesting device.
7. The desktop exchanges that material directly with the runtime, obtains
   runtime access plus a WebSocket ticket, and opens the ordinary Verde WSS
   session.

The control-plane API brokers identity, endpoint discovery, grants, revocation,
audit, and runtime lifecycle metadata. Normal prompts, terminal bytes, files,
and repository operations travel directly to the runtime through its existing
endpoint; they are not executed or retained by the control-plane application.
The endpoint must already be reachable by the desktop; Connect does not
establish network reachability for it.

## Connection supervision

There is one retry owner per runtime profile. UI components never create their
own transport or retry loops.

Each supervisor:

- resolves the saved profile into one prepared endpoint;
- obtains or refreshes the appropriate credential;
- opens one HTTP/WSS protocol session;
- synchronizes from bounded snapshot/change cursors;
- retries transient failures indefinitely with jittered exponential backoff;
- pauses without burning retries while the device is offline;
- remains blocked on authentication, identity, certificate, or configuration
  failures until the relevant input changes;
- resumes the same runtime-qualified threads and PTYs after reconnect;
- on the phone apps, keeps a ready connection for up to 30 s while the app is
  in the background, checks that it is still alive on return, and shows a
  quiet "Reconnecting…" notice only after about 2 s without a connection; and
- removes cached credentials and runtime-owned client state on explicit
  removal, without deleting server data.

SSH, direct HTTPS, and Connect-resolved targets differ only in endpoint
resolution and credential acquisition. Everything after the resolver uses the
same connection driver and daemon client.

## Delivery order

1. **Foundation landed:** identity-bound grant/device tables, one-time atomic
   exchange logic, scope-subset authentication, revocation, age-or-count
   retention, secret redaction, and tests.
2. **Local administration landed:** owner-only create/list/revoke commands for
   pairing grants and list/revoke commands for devices, exact generation
   targeting, strict inputs, and explicit one-time secret output.
3. **Loopback Pair exchange landed:** strict rate-limited exchange,
   verifier-only durable storage, and explicit lost-response semantics.
4. **Network enforcement landed:** short-lived verifier-only access tokens,
   atomic one-use WebSocket tickets, prompt revocation/expiry checks, shared
   per-RPC scope enforcement, and `access.pair.v1` advertisement.
5. **Desktop direct pairing landed:** one-link import, direct HTTPS/WSS,
   identity confirmation, credential references, OS credential-store
   persistence with an explicit memory-only fallback, and forget/re-pair.
   Connect discovery and bootstrap reuse the same direct transport.
6. Direct HTTPS/WSS profile support and certificate diagnostics landed for
   private CA/hostname-verified endpoints including Tailscale Serve.
7. Shared resolver/driver supervision across SSH and HTTPS.
8. Reconnectable PTYs, attachments, repositories, and provider login parity.
9. **Reference contract landed:** versioned OpenAPI/JSON Schema contract and
   generated JWS/JWE/JCS conformance vectors for Connect.
10. **Reference service landed:** self-hostable Bun/PostgreSQL control plane
    with generic OIDC, runtime linking/discovery, signed and replay-safe grant
    issuance, revocation/audit, and an operator-managed external endpoint
    adapter.
11. **Runtime Connect lifecycle landed:** owner-only daemon RPC/CLI login,
    link, status, unlink, logout, durable identity-bound state, public-v1
    proof/enrollment/JWE handling, bootstrap-grant validation, and the
    provider-neutral external endpoint seam. Operators supply the reachable
    HTTPS endpoint; no production tunnel runtime is bundled.
12. Version-skew guidance and safe service installation/update lifecycle.

The account-free Serve/Pair path is complete before Connect becomes a
requirement. A manually administered VM or container never needs a control
plane. Connect users may self-host the reference service with a compatible
OIDC provider and endpoint adapter; a Verde account or Verde-operated relay is
not required. Private Verde Cloud deployment and subscription features are not
an open-source completion gate.

## Pairing permission presets

`verde-server pair create --preset full|chat|monitor` (also accepted by
`verde-daemon pair create`) selects a durable preset. Omitting both `--preset`
and `--scope` selects **Full**. Explicit `--scope` options create a custom
grant and cannot be combined with `--preset`.

- **Full:** every supported scope, including terminal writes, process reads
  and writes, and device writes; no access-mode cap.
- **Chat:** runtime, chat, terminal, repository and device reads, chat writes
  (including approvals), and device writes for push; no process scopes,
  terminal writes or repository writes. Limited to supervised work, see
  [below](#devices-limited-to-supervised-work).
- **Monitor:** all read scopes plus device writes for push; no chat, terminal,
  repository or process writes.

For the desktop picker, use `headless.access_protocol.PAIRING_PRESETS` and
send the selected enum as `preset` in `daemon.access.pairing.create`, with
`access_protocol_version: 1` and optional `label` / `ttl_seconds`. Omit
`scopes`; do not send the old default scope array alongside the preset.
Grant create/list/exchange and device list/self responses expose nullable
`preset` and `max_access_mode`. Existing records remain custom/legacy
(`preset: null`) with unchanged scopes and no cap. Custom scope requests may
set `max_access_mode: "supervised"` too, but not together with
`terminal:write` or `process:write`. Grants made before that rule keep what
they have, and their terminals and processes are not supervised.

### Devices limited to supervised work

This is every device paired with **Chat**, or with a custom grant that has
`max_access_mode: "supervised"`. The daemon looks the limit up on every call,
so it doesn't depend on what the device says about itself.

**What such a device can do**

- Read chats, companions, schedules, files, changes and terminals, as far as
  its scopes go.
- Write in chats. The work it starts is supervised, also in a chat that has
  full access; the chat keeps its own level. That holds while the message
  waits, after a restart of Verde, for what a chat goes on with after an
  answer, and for the turn a parent chat gets for the report.
- Lower the level of a chat. Raising it is refused.
- Approve or deny an agent's own requests, stop chats, and pick one of the
  answers a question offers. In a chat that is working with full access it can't
  answer in its own words; it can send them as a message.
- Decline what a companion asks for, and pause or delete a schedule.
- Save files in the workspace's own folder, except `verde.toml` and anything
  whose path has a name starting with a dot. Commit, push, and pull and push of
  repositories in the workspace's folders, unless git would run a hook of that
  repository or another program that its settings name. Git LFS works through
  such a hook, so repositories that use it are pushed from the computer.
  Submodules are left as they are: they aren't fetched, pulled or pushed along.

**What it can't do**

- Join a turn that runs with full access. The message is sent when that turn
  is done.
- Use an agent that never asks: Pi and custom agents. It can still read and
  stop their chats.
- Work outside the folders of the workspaces that are open on the computer, or
  in one of their folders whose name starts with a dot, such as `.git` or
  `.claude`. A chat that the user keeps in such a place, also in a worktree
  below `.claude/worktrees`, can't be continued from it. One exception: when a
  chat reports back to the chat that gave it the work, that chat gets its turn
  for the report, supervised, wherever its folder is. A repository that is
  added to the workspace with such a folder of its own is open.
- Open workspaces, or create, change or run schedules.
- Allow what Verde itself asks about before a supervised chat uses the browser,
  a terminal, processes, panes, publishing or schedules, or writes into a chat
  with full access. It can say no; a yes is refused, and the request stays open
  for the computer or a device with full access. The apps still show their button
  for it, but the request says so. A request that only pauses or deletes a
  schedule it can allow, because it may do that itself.
- Create a companion or change what one is told to be, start a new
  conversation with her, or allow her more.
- Name a picture on the computer by its path, unless it lies in a workspace.

**Agents that work for it** get no more done than the device. They read, answer
for themselves and hand on supervised work. Verde's MCP tools refuse them
terminals, processes, the browser, approvals, schedules, pairing and settings,
also looking at a page in the browser, and the `verde` command refuses the
same. The same holds for an agent that
runs beside the chats for the device, for a command such as `/review`, the text
of a commit or pull request, a title or a quick answer. While one of them is at
work, a call that doesn't prove which chat it comes from is treated the same
way. When the device writes into a supervised turn that the user started, the
rest of that turn works for the device. Companions can still take notes.

**What the limit doesn't do**

- It keeps things from happening unasked. Whoever holds the device can approve
  what its chats ask for, so a lost device should be revoked.
- What an agent wrote stays. Files that a supervised chat changed may later be
  run or followed by the user or by a chat with full access, and Codex and a
  companion's own chat change files in their folder without asking.
- A chat is one conversation. Text the device wrote in it is still there when
  the next message comes with full access.
- Schedules that such a device made with an older Verde stay as they are. Look
  through them once.

**After an update** the protection is complete only once Verde's service has
been restarted; it can run on for days, and the gateway may be the new one
already. Until then the device keeps working as with v0.1.137: what it starts
is supervised. The new gateway refuses by itself what it can tell from the call:
the methods in the list above, shell commands, giving a supervised chat full
access, starting an agent that never asks, and an answer that an agent gave.
What only the service can check stays open until the restart:

- which folder, conversation, picture or file a call names, and whether git
  would run a hook;
- more messages into a running turn or a queue of an agent that never asks;
- answers in its own words, and steering a turn that runs with full access;
- what its work leads to later, and what the agents that work for it may do.

With an older gateway and a restarted service the device keeps working too. The
service then applies the limit to messages, answers, approvals and chat
settings, and the rest is as in v0.1.137.

Which method belongs to which group is decided in one table,
`PAIRED_RPC_METHODS` in `packages/headless/src/access_protocol.zig`. A method
can't be added without that decision, and a field that isn't listed there is
dropped. `packages/desktop/src/daemon/limited_device.zig` applies it.

When a message was sent with more access than the device has, the chat gets a
system line about it. Its identity is stable, so a retry doesn't add another.
Shell execution by a device of the older kind needs `confirmed: true`.

### What git starts when Verde uses it

This holds for every device and for the computer itself.

When you commit or push in Verde, git runs the repository's own hooks and
filters, as in a terminal. An agent may have changed them.

What Verde does without being asked, such as showing changes, taking a
checkpoint before a turn or writing a handoff, starts none of the programs that
the repository's own settings name, also not those of its submodules, and
fetches nothing. The settings you made for all your repositories count as
before, and so does Git LFS when it is found in a folder of your `PATH`. That
has a few effects:

- A file that a filter of the repository changes, for example one encrypted
  with git-crypt, has no preview. It can only be committed whole, and then it is
  stored as the filter leaves it. After a checkout, or when it was only saved
  again, such a file can show as changed although it isn't. `git status` in a
  terminal clears that.
- In a clone made without all contents, a file whose earlier version is missing
  has no preview either.
- Uncommitted changes inside a submodule aren't shown. A new commit in it is.

A supervised chat doesn't start in a folder that git keeps its own data in, such
as `.git`. Worktrees are ordinary folders and work as before, with one
exception: where the workspace's own folder is a bare repository, supervised
chats are refused in its worktrees, too, because the workspace's folder is git's
own. The same goes for every supervised chat of a workspace whose `verde.toml`
names a folder that git keeps its data in. Take that folder out, or open the
worktree as a workspace of its own.

Commits made with Verde's buttons aren't signed; see
[Signed commits](../packages/website/src/content/docs/chat.md#signed-commits).

## Pairing by approval

A computer on the same tailnet can pair without a code: the owner approves it
on the machine being reached. Runtimes that support it advertise
`access.pair.request.v1` in `/.well-known/verde-runtime`.

Requester (Add connection → Nearby machines): the desktop reads tailnet peers
from the local Tailscale LocalAPI (`/localapi/v0/status`), probes each online
peer at `https://<magicdns>/.well-known/verde-runtime` (port 443, then 8443),
and lists Verde machines. **Connect** generates a random 32-hex `request_id`
and sends:

```text
POST /auth/pair/request          {"access_protocol_version":1,"request_id":"<32-hex>","device_label":"lightning"}
→ 202 {"access_protocol_version":1,"status":"pending","match_code":"4F2K","expires_at_ms":…}
POST /auth/pair/request/status   {"access_protocol_version":1,"request_id":"<32-hex>"}
→ 200 {"status":"pending"|"denied"|"expired","match_code":"4F2K","expires_at_ms":…}
→ 200 {"status":"approved",…,"runtime_id","instance_id","grant_id","pairing_token","preset"}   (once)
```

The approved reply carries a one-time pairing grant (two-minute TTL) minted
exactly as `verde-daemon pair create --preset <chosen>` would. The requester
exchanges it through the ordinary `POST /auth/pair/exchange` with a fresh
`client_nonce`, stores the device credential by reference, and pins the
returned identity without a confirm click when it matches the `runtime_id`
in the approval. Later polls for the same id report `expired`.

Gateway rules: both endpoints exist only in trusted-proxy (Tailscale Serve)
mode and require the exact Serve envelope plus exactly one valid
`Tailscale-User-Login`; loopback/SSH requests get `403 tailscale_serve_required`,
tagged nodes `403 tailscale_identity_required`. Every submission counts against
its tailnet address (3 per 5 minutes, then a 10-minute block); status polls
with unknown ids are failure-limited. Polls are bound to the submitting login
and tailnet address. The daemon keeps at most 8 pending requests (2 per
login) in memory, expires them after 2 minutes, and drops them on restart.

Owner (the machine being reached): the daemon publishes a `notification`
change with resource id `access.pairing.requests`; the desktop reads
`daemon.access.pairing.request.list` (also at startup) and shows "lightning
(j.riche64@) wants to connect · Allow / Deny" with the permission preset
(default Full) and the same match code. `daemon.access.pairing.request.decide`
`{request_id, allow, preset}` answers it; Escape or Deny fails the request.
The four `daemon.access.pairing.request.*` methods are private-socket only
and blocked from every gateway forwarding surface.
