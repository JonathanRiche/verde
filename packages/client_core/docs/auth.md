# K-07 authentication engine

`src/auth.zig` plugs into the transactional host engine. It adds no C/JNI
exports. All effects use the existing revision-1 contract. `auth_harness.zig`
exercises the real host handle boundary without network, files, or live state.

Pairing proceeds through system-validated TLS probe → pinned public discovery
→ explicit trust proposal → durable profile acknowledgement → exchange →
durable credential acknowledgement → access token → single-use ticket → WS.
Every actual HTTP/WS effect includes the observed/accepted SPKI constraint.
Adapters must enforce it before sending bytes, including on pooled connections.
Discovery never changes the requested origin. Runtime/SPKI/origin changes need
explicit trust; an instance change on the same runtime/key updates the durable
profile before authentication resumes. Changed runtime identity cannot reuse an
old device credential.

Accepted links are exactly `verde://pair?...#code=...` and
`https://verdeai.dev/pair?...#code=...`. Both require one `host` and one
`grant_id`; unknown/duplicate query fields, noncanonical identifiers, insecure
origins, and secrets outside the fragment fail closed. The nonce is exactly 32
lowercase hex characters. A grant/nonce remains in private memory through a
lost response and credential-save failure, then is discarded after the durable
credential acknowledgement. There is no cross-process automatic pair retry.
Automatic exchange retries require `access.pair.idempotent.v1` from pinned
discovery. Legacy lost responses become `uncertain`; create a new grant.

## Local persistence and trust representation

Revision 1 does not prescribe record payloads or the SPKI string encoding.
K-07 uses canonical lowercase 64-character hex for SHA-256 SPKI digests and
versioned JSON bytes encoded in the existing `value_base64` field:

- `vc/1/<host_id>/profile`: `{version:1,origin,wss_url,spki_sha256,runtime_id,instance_id}`.
- `vc/1/<host_id>/credential`: `{version:1,runtime_id,device_id,device_credential,scopes}`.

A `hosts.items[].trust_proposal` is either null or
`{id,origin,spki_sha256,runtime_id}`. Proposal IDs are opaque
correlation IDs, invalidated with the transport generation. Accepted proposals
are not adopted until their write succeeds. Denial disables traffic. Storage
failures remain visible; `retry_connection` retries the failed read/write without
turning locked storage into an unpaired profile. The platform should pass stored
records back unchanged and protect credentials with Keystore/Keychain.

## Token and consumer integration

Tokens remain private in `State.auth`; queries contain no token/credential/grant.
Refresh is single-flight, two minutes before wall-clock expiry. Foreground and
network changes re-evaluate time and redo TLS/discovery whenever the transport
was invalidated. A ready session is held through a background for up to 30 s
(`link.zig`): during the hold auth neither refreshes, re-tickets nor reconnects,
and a `foreground` inside it keeps the existing token and socket (no TLS probe,
discovery, token or ticket). When the hold ends (timer, socket close, network
change, removal, shutdown, `grace_ms: 0`, or a `foreground` later than the
grace by either clock), backgrounding drops the token and verified TLS state and
cancels transport/timers, but preserves issued writes and their original
correlations; the next foreground redoes TLS/discovery as above.
Token replacement closes the previous socket and requests a fresh ticket.
No ticket is reused or put in a URL. Authentication stops in `repair_required`
after one rejected credential/token retry. Ordinary transport failures use the
shared bounded jittered exponential delay (0.5 s doubling to 30 s) and never imply
revocation. For a paired host in the foreground the next try begins at most 8 s after a
failed try, jitter included, for the first three minutes of failed attempts. A try that
hangs instead of failing comes on top of that. After the three minutes the 30 s apply,
because trying a computer that is switched off every 8 s would keep the phone's radio
awake. A changed network, a return to the foreground (also within the background hold),
`retry_connection` or any valid answer starts the delays over. Pairing always
uses the shared delay. This includes
TLS probes that fail before validating a peer due to a network error or timeout.
Adapters report the typed transport error separately from an untrusted peer;
certificate rejection still blocks the session and never retries as connectivity.

`auth_rpc.zig` bridges K-08's correlated HTTP completions: on a first 401 it
holds the rejected call, single-flights refresh, then re-emits exactly the same
encoded envelope and numeric RPC ID with a new effect ID and token. A second
401 finishes the rejected call and enters `repair_required`. A 403 is a scope
denial, never a refresh/re-pair trigger. Transport failures are never replayed.
The RPC call retains only its bounded request body and retry metadata for this
purpose. Background/network/trust invalidation cancels waiting retries too.

New tokens attach through K-08's `attachBearer`; initial/reconnected sessions
start its `core.status` → targeted `core.capabilities` handshake. Auth exposes
`unauthorized(tx, already_retried)` for future non-RPC HTTP consumers, which
must retain their own one-retry bit and rejected operation. Instance-only RPC
invalidation keeps the already verified TLS/token context; external lifecycle
and trust changes clear it. K-09 owns snapshot readiness/projections.

Conservative choices: discovery is required before credential transmission;
tokens with two minutes or less remaining are rejected to avoid refresh loops;
HTTP auth bodies are capped at 64 KiB; no redirects, cookies or Origin injection
are permitted. The adapter's existing HTTP contract enforces these restrictions.

## D-04 sign-out and local removal

`sign_out {host_id}` uses targeted, authenticated `device.self.revoke` and
consumes only its correlated RPC result. A rejected access token follows the
normal single refresh/retry flow; only a definitive repeated unauthorized
result marks the credential invalid. An identity mismatch or ordinary transport
failure never counts as revocation. Already invalid credentials can be removed
without another RPC. A successful result must have the expected device identity
and access protocol version.

Offline, unavailable authentication, timeout, cancellation and ambiguous
responses return an `uncertain` operation with `sign_out_unconfirmed`; persisted
credentials remain intact. The UI may retry with a new intent ID or explicitly
send `forget_host {host_id}`, warning that the device may still be listed on the
desktop and should be revoked there. `forget_host` is also accepted while a
revoke is still pending (for example behind a stalled token refresh); that
`sign_out` operation then becomes `uncertain`. Neither intent can target another
handle.

Once removal starts, transport/timers are cancelled, in-memory tokens and
projections are dropped, and `auth_state` becomes `signing_out`. The core deletes
`credential`, then `profile`, then K-16's `sync` resume checkpoint (cached
workspace/thread metadata), then K-17's `attention` and `push` records, then
every K-10 per-thread chat record (drafts and follow-ups), then the
`chat_index`. Each step waits for its secure-store acknowledgement.

The secure store cannot list keys, so K-17 keeps `vc/1/<host_id>/chat_index`
(`{version:1,digests:[<64 hex>],unsaved:[{workspace_id,thread_id}]}`; `unsaved` is
explained in [chat.md](chat.md)). It holds the digest of every chat record the
core has read, and a record is always read before its first write. Removal
deletes the union of that index and the live loaded threads. If this process
never loaded the index, it reads the index first. There are some residual
cases. A process death between a chat record's first write and the index write
can leave that one record behind. So can an unreadable index, or records
written by a development build from before K-17.
Failure leaves `sign_out_delete_failed` visible; `retry_connection` (or a new
removal intent) retries the failed delete without repeating remote revocation.
Only the final acknowledgement produces `auth_state:signed_out` and a succeeded
operation. Outstanding storage writes/reads must finish before removal starts.
A new pairing intent can then reuse the same host ID with fresh trust. Shutdown
still preserves pairing; it is not sign-out. Process interruption between deletes
can leave a pin but no credential, so no authenticated traffic can resume.

These intents are exported through the existing `Event` registry entry as
`EventSignOut` and `EventForgetHost`; no new C or JNI functions are required.
