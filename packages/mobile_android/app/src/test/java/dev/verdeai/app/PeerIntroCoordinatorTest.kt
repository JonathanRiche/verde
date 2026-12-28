package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.junit.Assert.*
import org.junit.Test

class PeerIntroCoordinatorTest {
    private class MemoryStore : SecureStore {
        val map = linkedMapOf<String, String>()
        /** Runs instead of the next read. */
        var nextRead: (suspend () -> String?)? = null
        override suspend fun get(key: String): String? = nextRead?.let { read -> nextRead = null; read() } ?: map[key]
        override suspend fun put(key: String, value: String) { map[key] = value }
        override suspend fun delete(key: String) { map.remove(key) }
    }

    private class FakeHostNode(
        val hostId: String,
        val runtimeId: String,
        val label: String,
        var supported: Boolean = true,
        var canManageDevices: Boolean = true,
        var introAuthorized: Boolean = true,
        var origin: String = "https://$hostId.tail.ts.net",
        var spki: String = "spki-$hostId",
        var extraEndpoints: List<PeerIntroEndpoint> = emptyList(),
        val pairedPeers: MutableList<PeerIntroPairedPeer> = mutableListOf(),
        val revokedPeers: MutableList<PeerIntroRevokedPeer> = mutableListOf(),
        var acceptStatusOverride: String? = null,
        var grantStatusOverride: String? = null,
    ) {
        var grantCalls = 0
        var acceptCalls = 0
        var clearGrantCalls = 0
        var lastAcceptedEndpoints: List<PeerIntroEndpoint> = emptyList()
        var lastGrantForce = false
        var lastAcceptForce = false
    }

    private class FakeClient(nodes: List<FakeHostNode>) : PeerIntroHostClient {
        val byId = nodes.associateBy { it.hostId }

        override suspend fun queryPeerIntro(hostId: String): PeerIntroView? {
            val n = byId[hostId] ?: return null
            return PeerIntroView(
                supported = n.supported,
                can_manage_devices = n.canManageDevices,
                origin = n.origin,
                spki_sha256 = n.spki,
            )
        }

        override suspend fun fetchStatus(hostId: String): PeerIntroStatus? {
            val n = byId[hostId] ?: return null
            val eps = listOf(PeerIntroEndpoint(kind = "direct_https", https_url = n.origin)) + n.extraEndpoints
            return PeerIntroStatus(
                intent_id = "st-$hostId",
                runtime_id = n.runtimeId,
                instance_id = "inst-$hostId",
                label = n.label,
                intro_authorized = n.introAuthorized,
                endpoints = eps,
                paired_peers = if (n.introAuthorized) n.pairedPeers.toList() else emptyList(),
                revoked_peers = if (n.introAuthorized) n.revokedPeers.toList() else emptyList(),
            )
        }

        override suspend fun requestGrant(
            hostId: String,
            peerRuntimeId: String,
            peerLabel: String,
            preset: String?,
            forceReintroduce: Boolean,
        ): PeerIntroGrant? {
            val n = byId[hostId] ?: return null
            n.grantCalls += 1
            n.lastGrantForce = forceReintroduce
            if (!forceReintroduce && n.revokedPeers.any { it.peer_runtime_id == peerRuntimeId }) {
                return PeerIntroGrant(intent_id = "g-$hostId", status = "peer_revoked", runtime_id = n.runtimeId)
            }
            if (forceReintroduce) {
                n.revokedPeers.removeAll { it.peer_runtime_id == peerRuntimeId }
            }
            val override = n.grantStatusOverride
            if (override != null && override != "issued") {
                return PeerIntroGrant(intent_id = "g-$hostId", status = override, runtime_id = n.runtimeId)
            }
            val eps = listOf(PeerIntroEndpoint(kind = "direct_https", https_url = n.origin)) + n.extraEndpoints
            return PeerIntroGrant(
                intent_id = "g-$hostId",
                status = "issued",
                runtime_id = n.runtimeId,
                instance_id = "inst-$hostId",
                label = n.label,
                grant_id = "grant-secret-${n.hostId}-${n.grantCalls}",
                pairing_token = "pair-token-secret-${n.hostId}-${n.grantCalls}",
                expires_at_ms = 9_999_999_999L,
                scopes = listOf("runtime:read", "chat:read", "chat:write"),
                preset = preset ?: "full",
                endpoints = eps,
            )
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
            val n = byId[hostId] ?: return null
            n.acceptCalls += 1
            n.lastAcceptedEndpoints = endpoints
            n.lastAcceptForce = forceReintroduce
            if (!forceReintroduce && n.revokedPeers.any { it.peer_runtime_id == targetRuntimeId }) {
                return PeerIntroAccept(intent_id = "a-$hostId", status = "peer_revoked", runtime_id = targetRuntimeId)
            }
            if (forceReintroduce) {
                n.revokedPeers.removeAll { it.peer_runtime_id == targetRuntimeId }
            }
            val override = n.acceptStatusOverride
            if (override != null && override != "paired") {
                return PeerIntroAccept(intent_id = "a-$hostId", status = override, runtime_id = targetRuntimeId)
            }
            if (n.pairedPeers.none { it.runtime_id == targetRuntimeId }) {
                n.pairedPeers.add(
                    PeerIntroPairedPeer(
                        runtime_id = targetRuntimeId,
                        profile_id = "prof-$targetRuntimeId",
                        label = targetLabel,
                        device_id = "peer-dev-$hostId-to-$targetRuntimeId",
                        revoked = false,
                    )
                )
            }
            return PeerIntroAccept(
                intent_id = "a-$hostId",
                status = "paired",
                runtime_id = targetRuntimeId,
                profile_id = "prof-$targetRuntimeId",
                device_id = "peer-dev-$hostId-to-$targetRuntimeId",
            )
        }

        override suspend fun clearGrant(hostId: String) {
            byId[hostId]?.let { it.clearGrantCalls += 1 }
        }
    }

    @Test
    fun `mutually introduces owned existing hosts without persisting secrets`() = runBlocking {
        val store = MemoryStore()
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS")
        val richetech = FakeHostNode(
            "richetech",
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "Richetech",
            extraEndpoints = listOf(PeerIntroEndpoint(kind = "hosted_relay", https_url = "https://relay.verdeai.dev/r/bbbb")),
        )
        val client = FakeClient(listOf(sls, richetech))
        var now = 1_000_000L
        val coordinator = PeerIntroCoordinator(store, client, nowMs = { now })

        val candidates = listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", HostOwnership.OWNED, paired = true, ready = true),
        )
        coordinator.reconcile(candidates)

        assertEquals(1, sls.grantCalls)
        assertEquals(1, sls.acceptCalls)
        assertEquals(1, sls.clearGrantCalls)
        assertEquals(1, richetech.grantCalls)
        assertEquals(1, richetech.acceptCalls)
        assertEquals(1, richetech.clearGrantCalls)

        // Merged SPKI pin onto direct_https and preserved future hosted_relay endpoint verbatim.
        val direct = sls.lastAcceptedEndpoints.find { it.kind == "direct_https" }
        assertEquals("spki-richetech", direct?.spki_sha256)
        assertTrue(sls.lastAcceptedEndpoints.any { it.kind == "hosted_relay" })

        // Durable ledger contains zero secrets.
        val rawLedger = store.get(PeerIntroCoordinator.LEDGER_KEY)
        assertNotNull(rawLedger)
        assertFalse(rawLedger!!.contains("pair-token-secret"))
        assertFalse(rawLedger.contains("grant-secret"))

        // Second reconcile is idempotent (already paired -> zero new grants).
        now += 5_000L
        coordinator.reconcile(candidates)
        assertEquals(1, sls.grantCalls)
        assertEquals(1, richetech.grantCalls)
        assertEquals(PeerIntroCoordinator.STATE_PAIRED, coordinator.links.value["sls"]?.first()?.state)
    }

    @Test
    fun `guest ownership and non-owner device scopes are never introduced`() = runBlocking {
        val store = MemoryStore()
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS")
        val guest = FakeHostNode("guest", "cccccccccccccccccccccccccccccccc", "FriendMac")
        val limited = FakeHostNode("limited", "dddddddddddddddddddddddddddddddd", "MonitorBox", canManageDevices = false)
        val client = FakeClient(listOf(sls, guest, limited))
        val coordinator = PeerIntroCoordinator(store, client, nowMs = { 10_000L })

        coordinator.reconcile(listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("guest", "FriendMac", HostOwnership.GUEST, paired = true, ready = true),
            PeerHostCandidate("limited", "MonitorBox", HostOwnership.OWNED, paired = true, ready = true),
        ))

        assertEquals(0, sls.grantCalls)
        assertEquals(0, sls.acceptCalls)
        assertEquals(0, guest.grantCalls)
        assertEquals(0, limited.grantCalls)
    }

    @Test
    fun `offline deferral recovers cleanly and unreachable uses exponential backoff`() = runBlocking {
        val store = MemoryStore()
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS")
        val richetech = FakeHostNode("richetech", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "Richetech")
        val client = FakeClient(listOf(sls, richetech))
        var now = 100_000L
        val coordinator = PeerIntroCoordinator(store, client, nowMs = { now })

        // 1. Richetech offline -> waiting, no grant burned.
        coordinator.reconcile(listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", HostOwnership.OWNED, paired = true, ready = false),
        ))
        assertEquals(0, richetech.grantCalls)
        assertEquals(PeerIntroCoordinator.STATE_WAITING, coordinator.links.value["sls"]?.first()?.state)

        // 2. Both online, but SLS -> Richetech exchange reports unreachable -> backoff (30s).
        sls.acceptStatusOverride = "unreachable"
        val bothReady = listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", HostOwnership.OWNED, paired = true, ready = true),
        )
        coordinator.reconcile(bothReady)
        assertEquals(1, sls.acceptCalls)
        assertEquals(PeerIntroCoordinator.STATE_BACKOFF, coordinator.links.value["sls"]?.first()?.state)

        // Within 30s backoff window -> skipped.
        now += 10_000L
        coordinator.reconcile(bothReady)
        assertEquals(1, sls.acceptCalls)

        // After 30s backoff expires and reachability recovers -> succeeds.
        sls.acceptStatusOverride = null
        now += 25_000L
        coordinator.reconcile(bothReady)
        assertEquals(2, sls.acceptCalls)
        assertEquals(PeerIntroCoordinator.STATE_PAIRED, coordinator.links.value["sls"]?.first()?.state)
    }

    @Test
    fun `intentional revocation sticks across restarts until explicit reconnect`() = runBlocking {
        val store = MemoryStore()
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS")
        val richetech = FakeHostNode(
            "richetech",
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "Richetech",
            revokedPeers = mutableListOf(
                PeerIntroRevokedPeer(
                    peer_runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                    direction = "inbound",
                    reason = "device_revoked",
                    revoked_at_ms = 50_000L,
                )
            ),
        )
        val client = FakeClient(listOf(sls, richetech))
        var now = 200_000L
        val coordinator = PeerIntroCoordinator(store, client, nowMs = { now })
        val bothReady = listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", HostOwnership.OWNED, paired = true, ready = true),
        )

        coordinator.reconcile(bothReady)
        assertEquals(0, richetech.grantCalls) // Respects status revocation immediately!
        val link = coordinator.links.value["sls"]?.first()
        assertEquals(PeerIntroCoordinator.STATE_REVOKED, link?.state)
        assertTrue(link?.canReconnect == true)

        // Fresh coordinator (simulating app restart) still respects revocation.
        now += 1_000_000L
        val restarted = PeerIntroCoordinator(store, client, nowMs = { now })
        restarted.reconcile(bothReady)
        assertEquals(0, richetech.grantCalls)
        assertEquals(PeerIntroCoordinator.STATE_REVOKED, restarted.links.value["sls"]?.first()?.state)

        // Explicit user Reconnect forces re-introduction and succeeds.
        restarted.reconcile(bothReady, forceSourceHostId = "sls", forceTargetKey = richetech.runtimeId)
        assertEquals(1, richetech.grantCalls)
        assertTrue(richetech.lastGrantForce)
        assertTrue(sls.lastAcceptForce)
        assertEquals(PeerIntroCoordinator.STATE_PAIRED, restarted.links.value["sls"]?.first()?.state)
    }

    /** Only this phone still knows that both directions were revoked; neither host reports it. */
    private fun revokedOnlyHere(): Triple<MemoryStore, List<FakeHostNode>, List<PeerHostCandidate>> {
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS")
        val richetech = FakeHostNode("richetech", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "Richetech")
        fun revoked(from: FakeHostNode, to: FakeHostNode) =
            PeerLedgerEntry(from.runtimeId, to.runtimeId, to.label, PeerIntroCoordinator.STATE_REVOKED)
        val store = MemoryStore()
        store.map[PeerIntroCoordinator.LEDGER_KEY] =
            CoreJson.encodeToString(PeerIntroLedger(entries = listOf(revoked(sls, richetech), revoked(richetech, sls))))
        return Triple(store, listOf(sls, richetech), listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", HostOwnership.OWNED, paired = true, ready = true),
        ))
    }

    @Test
    fun `a revoked link stays revoked when the first read of the record is interrupted`() = runBlocking {
        val (store, nodes, bothReady) = revokedOnlyHere()
        val coordinator = PeerIntroCoordinator(store, FakeClient(nodes), nowMs = { 200_000L })
        val reading = CompletableDeferred<Unit>()
        store.nextRead = { reading.complete(Unit); awaitCancellation() }
        val interrupted = launch { coordinator.reconcile(bothReady) }
        reading.await()
        interrupted.cancelAndJoin()

        coordinator.reconcile(bothReady)
        assertEquals(listOf(0, 0), nodes.map { it.grantCalls })
        assertEquals(PeerIntroCoordinator.STATE_REVOKED, coordinator.links.value["sls"]?.first()?.state)
    }

    @Test
    fun `nothing is linked or overwritten while the record cannot be read`() = runBlocking {
        val (store, nodes, bothReady) = revokedOnlyHere()
        val saved = store.map.toMap()
        val coordinator = PeerIntroCoordinator(store, FakeClient(nodes), nowMs = { 200_000L })
        store.nextRead = { throw java.io.IOException("fixture") }
        runCatching { coordinator.reconcile(bothReady) }
        assertEquals(listOf(0, 0), nodes.map { it.grantCalls })
        assertEquals(saved, store.map.toMap())

        coordinator.reconcile(bothReady)
        assertEquals(listOf(0, 0), nodes.map { it.grantCalls })
        assertEquals(PeerIntroCoordinator.STATE_REVOKED, coordinator.links.value["sls"]?.first()?.state)
    }

    @Test
    fun `older host without peer introduce capability surfaces update hint`() = runBlocking {
        val store = MemoryStore()
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS")
        val oldHost = FakeHostNode("old", "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", "OldRichetech", supported = false)
        val client = FakeClient(listOf(sls, oldHost))
        val coordinator = PeerIntroCoordinator(store, client, nowMs = { 50_000L })

        coordinator.reconcile(listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("old", "OldRichetech", HostOwnership.OWNED, paired = true, ready = true),
        ))

        assertEquals(0, oldHost.grantCalls)
        val summary = coordinator.links.value["sls"]?.first()
        assertEquals(PeerIntroCoordinator.STATE_UNSUPPORTED, summary?.state)
        assertEquals("Update Verde on OldRichetech to auto-link", summary?.detail)
    }

    @Test
    fun `legacy saved host JSON defaults ownership to unconfirmed and refuses auto-intro until confirmed`() = runBlocking {
        val legacyJson = """{"hosts":[{"id":"sls","label":"SLS"},{"id":"richetech","label":"Richetech"}],"active":"sls"}"""
        val decoded = CoreJson.decodeFromString<HostCatalog>(legacyJson)
        assertEquals(2, decoded.hosts.size)
        assertEquals(HostOwnership.UNCONFIRMED, decoded.hosts[0].ownership)
        assertEquals(HostOwnership.UNCONFIRMED, decoded.hosts[1].ownership)

        val store = MemoryStore()
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS", introAuthorized = true)
        val richetech = FakeHostNode("richetech", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "Richetech", introAuthorized = true)
        val client = FakeClient(listOf(sls, richetech))
        val coordinator = PeerIntroCoordinator(store, client, nowMs = { 50_000L })

        // Even with full-access + host intro_authorized=true, unconfirmed legacy hosts NEVER auto-link.
        coordinator.reconcile(listOf(
            PeerHostCandidate("sls", "SLS", decoded.hosts[0].ownership, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", decoded.hosts[1].ownership, paired = true, ready = true),
        ))
        assertEquals(0, sls.grantCalls)
        assertEquals(0, richetech.grantCalls)
        assertTrue(coordinator.links.value.isEmpty())

        // Confirming only ONE host is still insufficient.
        coordinator.reconcile(listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", HostOwnership.UNCONFIRMED, paired = true, ready = true),
        ))
        assertEquals(0, sls.grantCalls)
        assertEquals(0, richetech.grantCalls)

        // Confirming BOTH hosts unlocks mutual introduction.
        coordinator.reconcile(listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", HostOwnership.OWNED, paired = true, ready = true),
        ))
        assertEquals(1, sls.grantCalls)
        assertEquals(1, richetech.grantCalls)
        assertEquals(PeerIntroCoordinator.STATE_PAIRED, coordinator.links.value["sls"]?.first()?.state)
    }

    @Test
    fun `shared full-access host without host-side intro authorization is never introduced`() = runBlocking {
        val store = MemoryStore()
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS", introAuthorized = true)
        val sharedFull = FakeHostNode("shared", "ffffffffffffffffffffffffffffffff", "SharedMac", introAuthorized = false)
        val client = FakeClient(listOf(sls, sharedFull))
        val coordinator = PeerIntroCoordinator(store, client, nowMs = { 50_000L })

        coordinator.reconcile(listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("shared", "SharedMac", HostOwnership.OWNED, paired = true, ready = true),
        ))

        assertEquals(0, sls.grantCalls)
        assertEquals(0, sharedFull.grantCalls)
        assertEquals(0, sls.acceptCalls)
        assertEquals(0, sharedFull.acceptCalls)
        val summary = coordinator.links.value["sls"]?.first()
        assertEquals(PeerIntroCoordinator.STATE_HOST_AUTH_REQUIRED, summary?.state)
        assertEquals("Authorize on SharedMac to auto-link", summary?.detail)
    }

    @Test
    fun `cancelling reconcile during requestGrant propagates cancellation without recording backoff`() = runBlocking {
        val store = MemoryStore()
        val sls = FakeHostNode("sls", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "SLS")
        val richetech = FakeHostNode("richetech", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "Richetech")
        val base = FakeClient(listOf(sls, richetech))
        val grantStarted = CompletableDeferred<Unit>()
        var blockGrant = true
        val client = object : PeerIntroHostClient by base {
            override suspend fun requestGrant(
                hostId: String,
                peerRuntimeId: String,
                peerLabel: String,
                preset: String?,
                forceReintroduce: Boolean,
            ): PeerIntroGrant? {
                if (blockGrant) {
                    grantStarted.complete(Unit)
                    CompletableDeferred<Unit>().await()
                }
                return base.requestGrant(hostId, peerRuntimeId, peerLabel, preset, forceReintroduce)
            }
        }
        val coordinator = PeerIntroCoordinator(store, client, nowMs = { 50_000L })
        val candidates = listOf(
            PeerHostCandidate("sls", "SLS", HostOwnership.OWNED, paired = true, ready = true),
            PeerHostCandidate("richetech", "Richetech", HostOwnership.OWNED, paired = true, ready = true),
        )

        val job = launch { coordinator.reconcile(candidates) }
        grantStarted.await()
        job.cancelAndJoin()

        assertTrue(job.isCancelled)
        assertNull(store.get(PeerIntroCoordinator.LEDGER_KEY))
        assertTrue(coordinator.links.value.isEmpty())

        // Subsequent reconcile runs immediately instead of being delayed by a spurious backoff.
        blockGrant = false
        coordinator.reconcile(candidates)
        assertEquals(PeerIntroCoordinator.STATE_PAIRED, coordinator.links.value["sls"]?.first()?.state)
        assertEquals(PeerIntroCoordinator.STATE_PAIRED, coordinator.links.value["richetech"]?.first()?.state)
    }
}
