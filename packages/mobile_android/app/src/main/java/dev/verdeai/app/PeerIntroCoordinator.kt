package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.decodeFromJsonElement
import java.util.UUID

internal object HostOwnership {
    const val OWNED = "owned"
    const val GUEST = "guest"
    const val UNCONFIRMED = "unconfirmed"
    /** Fail closed: legacy or missing ownership is NEVER assumed to be owned. */
    fun normalize(value: String?): String = when (value) {
        OWNED -> OWNED
        GUEST -> GUEST
        else -> UNCONFIRMED
    }
}

internal data class PeerHostCandidate(
    val hostId: String,
    val label: String,
    val ownership: String = HostOwnership.UNCONFIRMED,
    val paired: Boolean,
    val ready: Boolean,
)

internal data class PeerLinkSummary(
    val sourceHostId: String,
    val targetHostId: String,
    val targetRuntimeId: String?,
    val targetLabel: String,
    val state: String,
    val canReconnect: Boolean,
    val detail: String,
)

/** Durable non-secret ledger entry; never stores tokens, grants, or credentials. */
@Serializable
internal data class PeerLedgerEntry(
    val source_runtime_id: String,
    val target_runtime_id: String,
    val target_label: String,
    val state: String,
    val attempts: Int = 0,
    val next_retry_ms: Long = 0,
    val updated_at_ms: Long = 0,
)

@Serializable
internal data class PeerIntroLedger(
    val version: Int = 1,
    val entries: List<PeerLedgerEntry> = emptyList(),
)

internal interface PeerIntroHostClient {
    suspend fun queryPeerIntro(hostId: String): PeerIntroView?
    suspend fun fetchStatus(hostId: String): PeerIntroStatus?
    suspend fun requestGrant(
        hostId: String,
        peerRuntimeId: String,
        peerLabel: String,
        preset: String?,
        forceReintroduce: Boolean,
    ): PeerIntroGrant?
    suspend fun submitAccept(
        hostId: String,
        targetRuntimeId: String,
        targetInstanceId: String?,
        targetLabel: String,
        grantId: String,
        pairingToken: String,
        expiresAtMs: Long?,
        endpoints: List<PeerIntroEndpoint>,
        forceReintroduce: Boolean,
    ): PeerIntroAccept?
    suspend fun clearGrant(hostId: String)
}

/** Live adapter talking to each host's own CoreHost handle. */
internal class CorePeerIntroClient(
    private val coreLookup: (String) -> CoreHost?,
) : PeerIntroHostClient {
    override suspend fun queryPeerIntro(hostId: String): PeerIntroView? {
        val core = coreLookup(hostId) ?: return null
        return try {
            CoreJson.decodeFromJsonElement<PeerIntroQuery>(core.query("peer_intro")).data
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
    }

    override suspend fun fetchStatus(hostId: String): PeerIntroStatus? {
        val core = coreLookup(hostId) ?: return null
        val intent = UUID.randomUUID().toString()
        val ok = sendAndWait(core, intent, 15_000L) { n, w ->
            EventPeerIntroStatus(now_ms = n, wall_time_ms = w, intent_id = intent)
        }
        if (!ok) return null
        val status = queryPeerIntro(hostId)?.status ?: return null
        return status.takeIf { it.intent_id == intent }
    }

    override suspend fun requestGrant(
        hostId: String,
        peerRuntimeId: String,
        peerLabel: String,
        preset: String?,
        forceReintroduce: Boolean,
    ): PeerIntroGrant? {
        val core = coreLookup(hostId) ?: return null
        val intent = UUID.randomUUID().toString()
        val ok = sendAndWait(core, intent, 15_000L) { n, w ->
            EventPeerIntroGrant(
                now_ms = n,
                wall_time_ms = w,
                intent_id = intent,
                peer_runtime_id = peerRuntimeId,
                peer_label = peerLabel,
                preset = preset,
                force_reintroduce = forceReintroduce,
            )
        }
        if (!ok) return null
        val grant = queryPeerIntro(hostId)?.grant ?: return null
        return grant.takeIf { it.intent_id == intent }
    }

    override suspend fun submitAccept(
        hostId: String,
        targetRuntimeId: String,
        targetInstanceId: String?,
        targetLabel: String,
        grantId: String,
        pairingToken: String,
        expiresAtMs: Long?,
        endpoints: List<PeerIntroEndpoint>,
        forceReintroduce: Boolean,
    ): PeerIntroAccept? {
        val core = coreLookup(hostId) ?: return null
        val intent = UUID.randomUUID().toString()
        val ok = sendAndWait(core, intent, 25_000L) { n, w ->
            EventPeerIntroAccept(
                now_ms = n,
                wall_time_ms = w,
                intent_id = intent,
                target_runtime_id = targetRuntimeId,
                target_instance_id = targetInstanceId,
                target_label = targetLabel,
                grant_id = grantId,
                pairing_token = pairingToken,
                expires_at_ms = expiresAtMs,
                endpoints = endpoints,
                force_reintroduce = forceReintroduce,
            )
        }
        if (!ok) return null
        val accept = queryPeerIntro(hostId)?.accept ?: return null
        return accept.takeIf { it.intent_id == intent }
    }

    override suspend fun clearGrant(hostId: String) {
        val core = coreLookup(hostId) ?: return
        try {
            val intent = UUID.randomUUID().toString()
            core.send { n, w -> EventPeerIntroClearGrant(now_ms = n, wall_time_ms = w, intent_id = intent) }
        } catch (_: Exception) {
        }
    }

    private suspend fun sendAndWait(
        core: CoreHost,
        intent: String,
        timeoutMs: Long,
        event: (Long, Long) -> Event,
    ): Boolean {
        try {
            core.send(event)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return false
        }
        return withTimeoutOrNull(timeoutMs) {
            core.operations
                .mapNotNull { q -> q?.data?.items?.find { it.intent_id == intent } }
                .first { it.state != "pending" }
                .state == "succeeded"
        } ?: false
    }
}

/**
 * Coordinates owner-authorized peer introductions across owned desktop hosts (`peer.introduce.v1`).
 *
 * Phone credentials are never copied: each target host mints a short-lived, single-use scoped
 * grant that the initiator host exchanges directly for its own independent device credential.
 */
internal class PeerIntroCoordinator(
    private val store: SecureStore,
    private val client: PeerIntroHostClient,
    private val nowMs: () -> Long = System::currentTimeMillis,
) {
    private val mutex = Mutex()
    private val mutableLinks = MutableStateFlow<Map<String, List<PeerLinkSummary>>>(emptyMap())
    val links: StateFlow<Map<String, List<PeerLinkSummary>>> = mutableLinks.asStateFlow()

    private var loaded = false
    private val ledger = linkedMapOf<Pair<String, String>, PeerLedgerEntry>()

    suspend fun reconcile(
        hosts: List<PeerHostCandidate>,
        forceSourceHostId: String? = null,
        forceTargetKey: String? = null,
    ) = mutex.withLock {
        ensureLoaded()
        val now = nowMs()
        val owned = hosts.filter { HostOwnership.normalize(it.ownership) == HostOwnership.OWNED && it.paired }
        if (owned.size < 2) {
            mutableLinks.value = emptyMap()
            return
        }

        data class HostSnapshot(
            val candidate: PeerHostCandidate,
            val view: PeerIntroView?,
            val status: PeerIntroStatus?,
            val endpoints: List<PeerIntroEndpoint>,
            val ineligibleNonOwner: Boolean,
            val unsupported: Boolean,
        )

        val snapshots = linkedMapOf<String, HostSnapshot>()
        for (host in owned) {
            if (!host.ready) {
                snapshots[host.hostId] = HostSnapshot(
                    candidate = host,
                    view = null,
                    status = null,
                    endpoints = emptyList(),
                    ineligibleNonOwner = false,
                    unsupported = false,
                )
                continue
            }
            val view = client.queryPeerIntro(host.hostId)
            if (view == null) {
                snapshots[host.hostId] = HostSnapshot(host, null, null, emptyList(), false, false)
                continue
            }
            if (!view.can_manage_devices) {
                snapshots[host.hostId] = HostSnapshot(host, view, null, emptyList(), ineligibleNonOwner = true, unsupported = false)
                continue
            }
            if (!view.supported) {
                snapshots[host.hostId] = HostSnapshot(host, view, null, emptyList(), ineligibleNonOwner = false, unsupported = true)
                continue
            }
            val status = client.fetchStatus(host.hostId)
            val mergedEndpoints = mergeEndpoints(status?.endpoints.orEmpty(), view.origin, view.spki_sha256)
            snapshots[host.hostId] = HostSnapshot(
                candidate = host,
                view = view,
                status = status,
                endpoints = mergedEndpoints,
                ineligibleNonOwner = false,
                unsupported = false,
            )
        }

        val summaries = linkedMapOf<String, MutableList<PeerLinkSummary>>()
        var ledgerDirty = false

        for (source in owned) {
            val snapA = snapshots[source.hostId] ?: continue
            if (snapA.ineligibleNonOwner) continue
            val list = summaries.getOrPut(source.hostId) { mutableListOf() }

            for (target in owned) {
                if (target.hostId == source.hostId) continue
                val snapB = snapshots[target.hostId] ?: continue
                if (snapB.ineligibleNonOwner) continue

                val statusA = snapA.status
                val statusB = snapB.status
                if (statusA != null && statusB != null && statusA.runtime_id == statusB.runtime_id) continue

                if (snapA.unsupported) {
                    list.add(PeerLinkSummary(
                        sourceHostId = source.hostId,
                        targetHostId = target.hostId,
                        targetRuntimeId = statusB?.runtime_id,
                        targetLabel = target.label,
                        state = STATE_UNSUPPORTED,
                        canReconnect = false,
                        detail = "Update Verde on ${source.label} to auto-link",
                    ))
                    continue
                }
                if (snapB.unsupported) {
                    list.add(PeerLinkSummary(
                        sourceHostId = source.hostId,
                        targetHostId = target.hostId,
                        targetRuntimeId = statusB?.runtime_id,
                        targetLabel = target.label,
                        state = STATE_UNSUPPORTED,
                        canReconnect = false,
                        detail = "Update Verde on ${target.label} to auto-link",
                    ))
                    continue
                }

                if (statusA == null || statusB == null) {
                    val existing = statusA?.runtime_id?.let { rtA ->
                        ledger.values.find { it.source_runtime_id == rtA && it.target_label == target.label }
                    }
                    if (existing != null && existing.state == STATE_REVOKED) {
                        list.add(PeerLinkSummary(
                            sourceHostId = source.hostId,
                            targetHostId = target.hostId,
                            targetRuntimeId = existing.target_runtime_id,
                            targetLabel = target.label,
                            state = STATE_REVOKED,
                            canReconnect = true,
                            detail = "Revoked on ${target.label}",
                        ))
                    } else if (existing != null && existing.state == STATE_PAIRED) {
                        list.add(PeerLinkSummary(
                            sourceHostId = source.hostId,
                            targetHostId = target.hostId,
                            targetRuntimeId = existing.target_runtime_id,
                            targetLabel = target.label,
                            state = STATE_PAIRED,
                            canReconnect = false,
                            detail = "Linked with ${target.label}",
                        ))
                    } else {
                        list.add(PeerLinkSummary(
                            sourceHostId = source.hostId,
                            targetHostId = target.hostId,
                            targetRuntimeId = statusB?.runtime_id,
                            targetLabel = target.label,
                            state = STATE_WAITING,
                            canReconnect = false,
                            detail = "Waiting for ${if (statusA == null) source.label else target.label}…",
                        ))
                    }
                    continue
                }

                if (!statusA.intro_authorized) {
                    list.add(PeerLinkSummary(
                        sourceHostId = source.hostId,
                        targetHostId = target.hostId,
                        targetRuntimeId = statusB.runtime_id,
                        targetLabel = target.label,
                        state = STATE_HOST_AUTH_REQUIRED,
                        canReconnect = false,
                        detail = "Authorize on ${source.label} to auto-link",
                    ))
                    continue
                }
                if (!statusB.intro_authorized) {
                    list.add(PeerLinkSummary(
                        sourceHostId = source.hostId,
                        targetHostId = target.hostId,
                        targetRuntimeId = statusB.runtime_id,
                        targetLabel = target.label,
                        state = STATE_HOST_AUTH_REQUIRED,
                        canReconnect = false,
                        detail = "Authorize on ${target.label} to auto-link",
                    ))
                    continue
                }

                val pairKey = statusA.runtime_id to statusB.runtime_id
                val forced = forceSourceHostId == source.hostId &&
                    (forceTargetKey == statusB.runtime_id || forceTargetKey == target.hostId)

                val alreadyPaired = statusA.paired_peers.any { it.runtime_id == statusB.runtime_id && !it.revoked }
                if (alreadyPaired) {
                    ledger[pairKey] = PeerLedgerEntry(
                        source_runtime_id = statusA.runtime_id,
                        target_runtime_id = statusB.runtime_id,
                        target_label = target.label,
                        state = STATE_PAIRED,
                        attempts = 0,
                        next_retry_ms = 0,
                        updated_at_ms = now,
                    )
                    ledgerDirty = true
                    list.add(PeerLinkSummary(
                        sourceHostId = source.hostId,
                        targetHostId = target.hostId,
                        targetRuntimeId = statusB.runtime_id,
                        targetLabel = target.label,
                        state = STATE_PAIRED,
                        canReconnect = false,
                        detail = "Linked with ${target.label}",
                    ))
                    continue
                }

                val revokedOnA = statusA.revoked_peers.any { it.peer_runtime_id == statusB.runtime_id }
                val revokedOnB = statusB.revoked_peers.any { it.peer_runtime_id == statusA.runtime_id }
                val prev = ledger[pairKey]
                val revokedInLedger = prev?.state == STATE_REVOKED

                if (!forced && (revokedOnA || revokedOnB || revokedInLedger)) {
                    ledger[pairKey] = PeerLedgerEntry(
                        source_runtime_id = statusA.runtime_id,
                        target_runtime_id = statusB.runtime_id,
                        target_label = target.label,
                        state = STATE_REVOKED,
                        attempts = 0,
                        next_retry_ms = 0,
                        updated_at_ms = now,
                    )
                    ledgerDirty = true
                    list.add(PeerLinkSummary(
                        sourceHostId = source.hostId,
                        targetHostId = target.hostId,
                        targetRuntimeId = statusB.runtime_id,
                        targetLabel = target.label,
                        state = STATE_REVOKED,
                        canReconnect = true,
                        detail = "Revoked on ${target.label}",
                    ))
                    continue
                }

                if (!forced && prev?.state == STATE_BACKOFF && now < prev.next_retry_ms) {
                    list.add(PeerLinkSummary(
                        sourceHostId = source.hostId,
                        targetHostId = target.hostId,
                        targetRuntimeId = statusB.runtime_id,
                        targetLabel = target.label,
                        state = STATE_BACKOFF,
                        canReconnect = true,
                        detail = "Retry queued for ${target.label}",
                    ))
                    continue
                }

                val grant = try {
                    client.requestGrant(
                        hostId = target.hostId,
                        peerRuntimeId = statusA.runtime_id,
                        peerLabel = statusA.label.ifBlank { source.label },
                        preset = "full",
                        forceReintroduce = forced,
                    )
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    null
                }

                try {
                    if (grant == null) {
                        recordBackoff(pairKey, target.label, prev, now)
                        ledgerDirty = true
                        list.add(backoffSummary(source.hostId, target.hostId, statusB.runtime_id, target.label))
                        continue
                    }
                    if (grant.status == "peer_revoked") {
                        ledger[pairKey] = PeerLedgerEntry(
                            source_runtime_id = statusA.runtime_id,
                            target_runtime_id = statusB.runtime_id,
                            target_label = target.label,
                            state = STATE_REVOKED,
                            attempts = 0,
                            next_retry_ms = 0,
                            updated_at_ms = now,
                        )
                        ledgerDirty = true
                        list.add(PeerLinkSummary(
                            sourceHostId = source.hostId,
                            targetHostId = target.hostId,
                            targetRuntimeId = statusB.runtime_id,
                            targetLabel = target.label,
                            state = STATE_REVOKED,
                            canReconnect = true,
                            detail = "Revoked on ${target.label}",
                        ))
                        continue
                    }
                    val grantId = grant.grant_id
                    val pairingToken = grant.pairing_token
                    if ((grant.status != "issued" && grant.status != "granted") || grantId.isNullOrBlank() || pairingToken.isNullOrBlank()) {
                        recordBackoff(pairKey, target.label, prev, now)
                        ledgerDirty = true
                        list.add(backoffSummary(source.hostId, target.hostId, statusB.runtime_id, target.label))
                        continue
                    }

                    val endpoints = mergeEndpoints(
                        if (grant.endpoints.isNotEmpty()) grant.endpoints else snapB.endpoints,
                        snapB.view?.origin,
                        snapB.view?.spki_sha256,
                    )
                    if (endpoints.isEmpty()) {
                        recordBackoff(pairKey, target.label, prev, now)
                        ledgerDirty = true
                        list.add(backoffSummary(source.hostId, target.hostId, statusB.runtime_id, target.label))
                        continue
                    }

                    val accept = client.submitAccept(
                        hostId = source.hostId,
                        targetRuntimeId = statusB.runtime_id,
                        targetInstanceId = grant.instance_id ?: statusB.instance_id,
                        targetLabel = grant.label?.takeIf { it.isNotBlank() } ?: target.label,
                        grantId = grantId,
                        pairingToken = pairingToken,
                        expiresAtMs = grant.expires_at_ms,
                        endpoints = endpoints,
                        forceReintroduce = forced,
                    )

                    when (accept?.status) {
                        "paired", "already_paired" -> {
                            ledger[pairKey] = PeerLedgerEntry(
                                source_runtime_id = statusA.runtime_id,
                                target_runtime_id = statusB.runtime_id,
                                target_label = target.label,
                                state = STATE_PAIRED,
                                attempts = 0,
                                next_retry_ms = 0,
                                updated_at_ms = now,
                            )
                            ledgerDirty = true
                            list.add(PeerLinkSummary(
                                sourceHostId = source.hostId,
                                targetHostId = target.hostId,
                                targetRuntimeId = statusB.runtime_id,
                                targetLabel = target.label,
                                state = STATE_PAIRED,
                                canReconnect = false,
                                detail = "Linked with ${target.label}",
                            ))
                        }
                        "peer_revoked" -> {
                            ledger[pairKey] = PeerLedgerEntry(
                                source_runtime_id = statusA.runtime_id,
                                target_runtime_id = statusB.runtime_id,
                                target_label = target.label,
                                state = STATE_REVOKED,
                                attempts = 0,
                                next_retry_ms = 0,
                                updated_at_ms = now,
                            )
                            ledgerDirty = true
                            list.add(PeerLinkSummary(
                                sourceHostId = source.hostId,
                                targetHostId = target.hostId,
                                targetRuntimeId = statusB.runtime_id,
                                targetLabel = target.label,
                                state = STATE_REVOKED,
                                canReconnect = true,
                                detail = "Revoked on ${target.label}",
                            ))
                        }
                        else -> {
                            recordBackoff(pairKey, target.label, prev, now)
                            ledgerDirty = true
                            list.add(backoffSummary(source.hostId, target.hostId, statusB.runtime_id, target.label))
                        }
                    }
                } finally {
                    // Always wipe the single-use grant from client_core memory immediately after handoff.
                    withContext(NonCancellable) { client.clearGrant(target.hostId) }
                }
            }
        }

        if (ledgerDirty) persistLedger()
        mutableLinks.value = summaries.mapValues { it.value.toList() }
    }

    private fun recordBackoff(
        key: Pair<String, String>,
        targetLabel: String,
        prev: PeerLedgerEntry?,
        now: Long,
    ) {
        val attempts = ((prev?.attempts ?: 0) + 1).coerceAtMost(100)
        val delay = BACKOFF_MS[(attempts - 1).coerceAtMost(BACKOFF_MS.lastIndex)]
        ledger[key] = PeerLedgerEntry(
            source_runtime_id = key.first,
            target_runtime_id = key.second,
            target_label = targetLabel,
            state = STATE_BACKOFF,
            attempts = attempts,
            next_retry_ms = now + delay,
            updated_at_ms = now,
        )
    }

    private fun backoffSummary(
        sourceHostId: String,
        targetHostId: String,
        targetRuntimeId: String,
        targetLabel: String,
    ) = PeerLinkSummary(
        sourceHostId = sourceHostId,
        targetHostId = targetHostId,
        targetRuntimeId = targetRuntimeId,
        targetLabel = targetLabel,
        state = STATE_BACKOFF,
        canReconnect = true,
        detail = "Retry queued for $targetLabel",
    )

    private suspend fun ensureLoaded() {
        if (loaded) return
        try {
            val raw = store.get(LEDGER_KEY)
            if (raw != null) {
                val decoded = CoreJson.decodeFromString<PeerIntroLedger>(raw)
                ledger.clear()
                for (entry in decoded.entries) {
                    ledger[entry.source_runtime_id to entry.target_runtime_id] = entry
                }
            }
            loaded = true
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            ledger.clear()
            loaded = true
        }
    }

    private suspend fun persistLedger() {
        try {
            store.put(LEDGER_KEY, CoreJson.encodeToString(PeerIntroLedger(version = 1, entries = ledger.values.toList())))
        } catch (_: Exception) {
        }
    }

    companion object {
        const val LEDGER_KEY = "android/1/peer_intro"
        const val STATE_PAIRED = "paired"
        const val STATE_REVOKED = "revoked"
        const val STATE_BACKOFF = "backoff"
        const val STATE_WAITING = "waiting"
        const val STATE_UNSUPPORTED = "unsupported"
        const val STATE_HOST_AUTH_REQUIRED = "host_auth_required"
        val BACKOFF_MS = longArrayOf(30_000L, 120_000L, 600_000L, 1_800_000L)

        internal fun mergeEndpoints(
            advertised: List<PeerIntroEndpoint>,
            origin: String?,
            spkiSha256: String?,
        ): List<PeerIntroEndpoint> {
            val normalizedOrigin = origin?.trimEnd('/')?.takeIf { it.isNotBlank() }
            val result = mutableListOf<PeerIntroEndpoint>()
            var sawDirectMatchingOrigin = false
            for (ep in advertised) {
                val epOrigin = ep.https_url.trimEnd('/')
                if (ep.kind == "direct_https" && normalizedOrigin != null && epOrigin == normalizedOrigin) {
                    sawDirectMatchingOrigin = true
                    result.add(if (ep.spki_sha256.isNullOrBlank() && !spkiSha256.isNullOrBlank()) ep.copy(spki_sha256 = spkiSha256) else ep)
                } else {
                    result.add(ep)
                }
            }
            if (!sawDirectMatchingOrigin && normalizedOrigin != null) {
                result.add(PeerIntroEndpoint(kind = "direct_https", https_url = normalizedOrigin, spki_sha256 = spkiSha256))
            }
            return result
        }
    }
}
