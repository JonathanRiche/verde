import XCTest
@testable import VerdeApp

@MainActor
final class PeerIntroCoordinatorTests: XCTestCase {
    private final class MemorySecureStorage: SecureStorage {
        var map: [String: Data] = [:]
        var locked = false
        func get(_ key: String) throws -> Data? {
            if locked { throw StorageError(code: .locked) }
            return map[key]
        }
        func put(_ key: String, value: Data) throws { map[key] = value }
        func delete(_ key: String) throws { map.removeValue(forKey: key) }
    }

    private final class FakeHostNode {
        let hostID: String
        let runtimeID: String
        let label: String
        var supported: Bool
        var canManageDevices: Bool
        var introAuthorized: Bool
        var origin: String
        var spki: String
        var extraEndpoints: [PeerIntroEndpoint]
        var pairedPeers: [PeerIntroPairedPeer]
        var revokedPeers: [PeerIntroRevokedPeer]
        var acceptStatusOverride: String?
        var grantStatusOverride: String?

        var grantCalls = 0
        var acceptCalls = 0
        var clearGrantCalls = 0
        var lastAcceptedEndpoints: [PeerIntroEndpoint] = []
        var lastGrantForce = false
        var lastAcceptForce = false

        init(
            hostID: String,
            runtimeID: String,
            label: String,
            supported: Bool = true,
            canManageDevices: Bool = true,
            introAuthorized: Bool = true,
            extraEndpoints: [PeerIntroEndpoint] = [],
            pairedPeers: [PeerIntroPairedPeer] = [],
            revokedPeers: [PeerIntroRevokedPeer] = []
        ) {
            self.hostID = hostID
            self.runtimeID = runtimeID
            self.label = label
            self.supported = supported
            self.canManageDevices = canManageDevices
            self.introAuthorized = introAuthorized
            self.origin = "https://\(hostID).tail.ts.net"
            self.spki = "spki-\(hostID)"
            self.extraEndpoints = extraEndpoints
            self.pairedPeers = pairedPeers
            self.revokedPeers = revokedPeers
        }
    }

    private final class FakeClient: PeerIntroHostClient {
        let byID: [String: FakeHostNode]

        init(_ nodes: [FakeHostNode]) {
            var dict: [String: FakeHostNode] = [:]
            for n in nodes { dict[n.hostID] = n }
            self.byID = dict
        }

        func queryPeerIntro(hostID: String) async -> PeerIntroView? {
            guard let n = byID[hostID] else { return nil }
            return PeerIntroView(
                supported: n.supported,
                can_manage_devices: n.canManageDevices,
                origin: n.origin,
                spki_sha256: n.spki
            )
        }

        func fetchStatus(hostID: String) async -> PeerIntroStatus? {
            guard let n = byID[hostID] else { return nil }
            let eps = [PeerIntroEndpoint(kind: "direct_https", https_url: n.origin)] + n.extraEndpoints
            return PeerIntroStatus(
                intent_id: "st-\(hostID)",
                runtime_id: n.runtimeID,
                instance_id: "inst-\(hostID)",
                label: n.label,
                intro_authorized: n.introAuthorized,
                endpoints: eps,
                paired_peers: n.introAuthorized ? n.pairedPeers : [],
                revoked_peers: n.introAuthorized ? n.revokedPeers : []
            )
        }

        func requestGrant(
            hostID: String,
            peerRuntimeID: String,
            peerLabel: String,
            preset: String?,
            forceReintroduce: Bool
        ) async -> PeerIntroGrant? {
            guard let n = byID[hostID] else { return nil }
            n.grantCalls += 1
            n.lastGrantForce = forceReintroduce
            if !forceReintroduce && n.revokedPeers.contains(where: { $0.peer_runtime_id == peerRuntimeID }) {
                return PeerIntroGrant(intent_id: "g-\(hostID)", status: "peer_revoked", runtime_id: n.runtimeID)
            }
            if forceReintroduce {
                n.revokedPeers.removeAll { $0.peer_runtime_id == peerRuntimeID }
            }
            if let override = n.grantStatusOverride, override != "issued" {
                return PeerIntroGrant(intent_id: "g-\(hostID)", status: override, runtime_id: n.runtimeID)
            }
            let eps = [PeerIntroEndpoint(kind: "direct_https", https_url: n.origin)] + n.extraEndpoints
            return PeerIntroGrant(
                intent_id: "g-\(hostID)",
                status: "issued",
                runtime_id: n.runtimeID,
                instance_id: "inst-\(hostID)",
                label: n.label,
                grant_id: "grant-secret-\(n.hostID)-\(n.grantCalls)",
                pairing_token: "pair-token-secret-\(n.hostID)-\(n.grantCalls)",
                expires_at_ms: 9_999_999_999,
                scopes: ["runtime:read", "chat:read", "chat:write"],
                preset: preset ?? "full",
                endpoints: eps
            )
        }

        func submitAccept(
            hostID: String,
            targetRuntimeID: String,
            targetInstanceID: String?,
            targetLabel: String,
            grantID: String,
            pairingToken: String,
            expiresAtMs: Int64?,
            endpoints: [PeerIntroEndpoint],
            forceReintroduce: Bool
        ) async -> PeerIntroAccept? {
            guard let n = byID[hostID] else { return nil }
            n.acceptCalls += 1
            n.lastAcceptedEndpoints = endpoints
            n.lastAcceptForce = forceReintroduce
            if !forceReintroduce && n.revokedPeers.contains(where: { $0.peer_runtime_id == targetRuntimeID }) {
                return PeerIntroAccept(intent_id: "a-\(hostID)", status: "peer_revoked", runtime_id: targetRuntimeID)
            }
            if forceReintroduce {
                n.revokedPeers.removeAll { $0.peer_runtime_id == targetRuntimeID }
            }
            if let override = n.acceptStatusOverride, override != "paired" {
                return PeerIntroAccept(intent_id: "a-\(hostID)", status: override, runtime_id: targetRuntimeID)
            }
            if !n.pairedPeers.contains(where: { $0.runtime_id == targetRuntimeID }) {
                n.pairedPeers.append(PeerIntroPairedPeer(
                    runtime_id: targetRuntimeID,
                    profile_id: "prof-\(targetRuntimeID)",
                    label: targetLabel,
                    device_id: "peer-dev-\(hostID)-to-\(targetRuntimeID)",
                    revoked: false
                ))
            }
            return PeerIntroAccept(
                intent_id: "a-\(hostID)",
                status: "paired",
                runtime_id: targetRuntimeID,
                profile_id: "prof-\(targetRuntimeID)",
                device_id: "peer-dev-\(hostID)-to-\(targetRuntimeID)"
            )
        }

        func clearGrant(hostID: String) async {
            byID[hostID]?.clearGrantCalls += 1
        }
    }

    func testMutuallyIntroducesOwnedExistingHostsWithoutPersistingSecrets() async throws {
        let storage = MemorySecureStorage()
        let sls = FakeHostNode(hostID: "sls", runtimeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", label: "SLS")
        let richetech = FakeHostNode(
            hostID: "richetech",
            runtimeID: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            label: "Richetech",
            extraEndpoints: [PeerIntroEndpoint(kind: "hosted_relay", https_url: "https://relay.verdeai.dev/r/bbbb")]
        )
        let client = FakeClient([sls, richetech])
        var now: Int64 = 1_000_000
        let coordinator = PeerIntroCoordinator(storage: storage, client: client, nowMs: { now })

        let candidates = [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "richetech", label: "Richetech", ownership: HostOwnership.owned, paired: true, ready: true),
        ]
        await coordinator.reconcile(hosts: candidates)

        XCTAssertEqual(sls.grantCalls, 1)
        XCTAssertEqual(sls.acceptCalls, 1)
        XCTAssertEqual(sls.clearGrantCalls, 1)
        XCTAssertEqual(richetech.grantCalls, 1)
        XCTAssertEqual(richetech.acceptCalls, 1)
        XCTAssertEqual(richetech.clearGrantCalls, 1)

        let direct = sls.lastAcceptedEndpoints.first { $0.kind == "direct_https" }
        XCTAssertEqual(direct?.spki_sha256, "spki-richetech")
        XCTAssertTrue(sls.lastAcceptedEndpoints.contains { $0.kind == "hosted_relay" })

        let rawLedgerData = try XCTUnwrap(storage.map[PeerIntroCoordinator.ledgerKey])
        let rawLedger = try XCTUnwrap(String(data: rawLedgerData, encoding: .utf8))
        XCTAssertFalse(rawLedger.contains("pair-token-secret"))
        XCTAssertFalse(rawLedger.contains("grant-secret"))

        now += 5_000
        await coordinator.reconcile(hosts: candidates)
        XCTAssertEqual(sls.grantCalls, 1)
        XCTAssertEqual(richetech.grantCalls, 1)
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.statePaired)
    }

    func testGuestOwnershipAndNonOwnerDeviceScopesNeverIntroduced() async {
        let storage = MemorySecureStorage()
        let sls = FakeHostNode(hostID: "sls", runtimeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", label: "SLS")
        let guest = FakeHostNode(hostID: "guest", runtimeID: "cccccccccccccccccccccccccccccccc", label: "FriendMac")
        let limited = FakeHostNode(hostID: "limited", runtimeID: "dddddddddddddddddddddddddddddddd", label: "MonitorBox", canManageDevices: false)
        let client = FakeClient([sls, guest, limited])
        let coordinator = PeerIntroCoordinator(storage: storage, client: client, nowMs: { 10_000 })

        await coordinator.reconcile(hosts: [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "guest", label: "FriendMac", ownership: HostOwnership.guest, paired: true, ready: true),
            PeerHostCandidate(hostID: "limited", label: "MonitorBox", ownership: HostOwnership.owned, paired: true, ready: true),
        ])

        XCTAssertEqual(sls.grantCalls, 0)
        XCTAssertEqual(sls.acceptCalls, 0)
        XCTAssertEqual(guest.grantCalls, 0)
        XCTAssertEqual(limited.grantCalls, 0)
    }

    func testOfflineDeferralAndUnreachableExponentialBackoff() async {
        let storage = MemorySecureStorage()
        let sls = FakeHostNode(hostID: "sls", runtimeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", label: "SLS")
        let richetech = FakeHostNode(hostID: "richetech", runtimeID: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", label: "Richetech")
        let client = FakeClient([sls, richetech])
        var now: Int64 = 100_000
        let coordinator = PeerIntroCoordinator(storage: storage, client: client, nowMs: { now })

        await coordinator.reconcile(hosts: [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "richetech", label: "Richetech", ownership: HostOwnership.owned, paired: true, ready: false),
        ])
        XCTAssertEqual(richetech.grantCalls, 0)
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.stateWaiting)

        sls.acceptStatusOverride = "unreachable"
        let bothReady = [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "richetech", label: "Richetech", ownership: HostOwnership.owned, paired: true, ready: true),
        ]
        await coordinator.reconcile(hosts: bothReady)
        XCTAssertEqual(sls.acceptCalls, 1)
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.stateBackoff)

        now += 10_000
        await coordinator.reconcile(hosts: bothReady)
        XCTAssertEqual(sls.acceptCalls, 1)

        sls.acceptStatusOverride = nil
        now += 25_000
        await coordinator.reconcile(hosts: bothReady)
        XCTAssertEqual(sls.acceptCalls, 2)
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.statePaired)
    }

    func testIntentionalRevocationSticksAcrossRestartsUntilExplicitReconnect() async {
        let storage = MemorySecureStorage()
        let sls = FakeHostNode(hostID: "sls", runtimeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", label: "SLS")
        let richetech = FakeHostNode(
            hostID: "richetech",
            runtimeID: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            label: "Richetech",
            revokedPeers: [
                PeerIntroRevokedPeer(
                    peer_runtime_id: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                    direction: "inbound",
                    reason: "device_revoked",
                    revoked_at_ms: 50_000
                )
            ]
        )
        let client = FakeClient([sls, richetech])
        var now: Int64 = 200_000
        let coordinator = PeerIntroCoordinator(storage: storage, client: client, nowMs: { now })
        let bothReady = [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "richetech", label: "Richetech", ownership: HostOwnership.owned, paired: true, ready: true),
        ]

        await coordinator.reconcile(hosts: bothReady)
        XCTAssertEqual(richetech.grantCalls, 0)
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.stateRevoked)
        XCTAssertEqual(coordinator.links["sls"]?.first?.canReconnect, true)

        now += 1_000_000
        let restarted = PeerIntroCoordinator(storage: storage, client: client, nowMs: { now })
        await restarted.reconcile(hosts: bothReady)
        XCTAssertEqual(richetech.grantCalls, 0)
        XCTAssertEqual(restarted.links["sls"]?.first?.state, PeerIntroCoordinator.stateRevoked)

        await restarted.reconcile(hosts: bothReady, forceSourceHostID: "sls", forceTargetKey: richetech.runtimeID)
        XCTAssertEqual(richetech.grantCalls, 1)
        XCTAssertTrue(richetech.lastGrantForce)
        XCTAssertTrue(sls.lastAcceptForce)
        XCTAssertEqual(restarted.links["sls"]?.first?.state, PeerIntroCoordinator.statePaired)
    }

    /// Only this phone still knows that both directions were revoked; neither host reports it.
    func testNothingIsLinkedOrOverwrittenWhileTheRecordCannotBeRead() async throws {
        let storage = MemorySecureStorage()
        let sls = FakeHostNode(hostID: "sls", runtimeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", label: "SLS")
        let richetech = FakeHostNode(hostID: "richetech", runtimeID: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", label: "Richetech")
        func revoked(_ from: FakeHostNode, _ to: FakeHostNode) -> PeerLedgerEntry {
            PeerLedgerEntry(source_runtime_id: from.runtimeID, target_runtime_id: to.runtimeID, target_label: to.label,
                            state: PeerIntroCoordinator.stateRevoked, attempts: 0, next_retry_ms: 0, updated_at_ms: 0)
        }
        let record = try JSONEncoder().encode(PeerIntroLedger(version: 1, entries: [revoked(sls, richetech), revoked(richetech, sls)]))
        storage.map[PeerIntroCoordinator.ledgerKey] = record
        let coordinator = PeerIntroCoordinator(storage: storage, client: FakeClient([sls, richetech]), nowMs: { 200_000 })
        let bothReady = [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "richetech", label: "Richetech", ownership: HostOwnership.owned, paired: true, ready: true),
        ]

        storage.locked = true
        await coordinator.reconcile(hosts: bothReady)
        XCTAssertEqual([sls.grantCalls, richetech.grantCalls], [0, 0])
        XCTAssertEqual(storage.map[PeerIntroCoordinator.ledgerKey], record)

        storage.locked = false
        await coordinator.reconcile(hosts: bothReady)
        XCTAssertEqual([sls.grantCalls, richetech.grantCalls], [0, 0])
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.stateRevoked)
    }

    func testOlderHostWithoutCapabilitySurfacesUpdateHint() async {
        let storage = MemorySecureStorage()
        let sls = FakeHostNode(hostID: "sls", runtimeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", label: "SLS")
        let oldHost = FakeHostNode(hostID: "old", runtimeID: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", label: "OldRichetech", supported: false)
        let client = FakeClient([sls, oldHost])
        let coordinator = PeerIntroCoordinator(storage: storage, client: client, nowMs: { 50_000 })

        await coordinator.reconcile(hosts: [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "old", label: "OldRichetech", ownership: HostOwnership.owned, paired: true, ready: true),
        ])

        XCTAssertEqual(oldHost.grantCalls, 0)
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.stateUnsupported)
        XCTAssertEqual(coordinator.links["sls"]?.first?.detail, "Update Verde on OldRichetech to auto-link")
    }

    func testLegacySavedHostJsonDefaultsOwnershipToUnconfirmedAndRefusesAutoIntroUntilConfirmed() async throws {
        let legacy = Data("""
        {"hosts":[{"id":"sls","label":"SLS"},{"id":"richetech","label":"Richetech"}],"active":"sls"}
        """.utf8)
        let decoded = try JSONDecoder().decode(HostCatalog.self, from: legacy)
        XCTAssertEqual(decoded.hosts.count, 2)
        XCTAssertEqual(decoded.hosts[0].ownership, HostOwnership.unconfirmed)
        XCTAssertEqual(decoded.hosts[1].ownership, HostOwnership.unconfirmed)

        let storage = MemorySecureStorage()
        let sls = FakeHostNode(hostID: "sls", runtimeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", label: "SLS", introAuthorized: true)
        let richetech = FakeHostNode(hostID: "richetech", runtimeID: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", label: "Richetech", introAuthorized: true)
        let client = FakeClient([sls, richetech])
        let coordinator = PeerIntroCoordinator(storage: storage, client: client, nowMs: { 50_000 })

        await coordinator.reconcile(hosts: [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: decoded.hosts[0].ownership, paired: true, ready: true),
            PeerHostCandidate(hostID: "richetech", label: "Richetech", ownership: decoded.hosts[1].ownership, paired: true, ready: true),
        ])
        XCTAssertEqual(sls.grantCalls, 0)
        XCTAssertEqual(richetech.grantCalls, 0)
        XCTAssertTrue(coordinator.links.isEmpty)

        // Confirming only ONE host is still insufficient.
        await coordinator.reconcile(hosts: [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "richetech", label: "Richetech", ownership: HostOwnership.unconfirmed, paired: true, ready: true),
        ])
        XCTAssertEqual(sls.grantCalls, 0)
        XCTAssertEqual(richetech.grantCalls, 0)

        // Confirming BOTH hosts unlocks mutual introduction.
        await coordinator.reconcile(hosts: [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "richetech", label: "Richetech", ownership: HostOwnership.owned, paired: true, ready: true),
        ])
        XCTAssertEqual(sls.grantCalls, 1)
        XCTAssertEqual(richetech.grantCalls, 1)
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.statePaired)
    }

    func testSharedFullAccessHostWithoutHostSideIntroAuthorizationIsNeverIntroduced() async {
        let storage = MemorySecureStorage()
        let sls = FakeHostNode(hostID: "sls", runtimeID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", label: "SLS", introAuthorized: true)
        let sharedFull = FakeHostNode(hostID: "shared", runtimeID: "ffffffffffffffffffffffffffffffff", label: "SharedMac", introAuthorized: false)
        let client = FakeClient([sls, sharedFull])
        let coordinator = PeerIntroCoordinator(storage: storage, client: client, nowMs: { 50_000 })

        await coordinator.reconcile(hosts: [
            PeerHostCandidate(hostID: "sls", label: "SLS", ownership: HostOwnership.owned, paired: true, ready: true),
            PeerHostCandidate(hostID: "shared", label: "SharedMac", ownership: HostOwnership.owned, paired: true, ready: true),
        ])

        XCTAssertEqual(sls.grantCalls, 0)
        XCTAssertEqual(sharedFull.grantCalls, 0)
        XCTAssertEqual(sls.acceptCalls, 0)
        XCTAssertEqual(sharedFull.acceptCalls, 0)
        XCTAssertEqual(coordinator.links["sls"]?.first?.state, PeerIntroCoordinator.stateHostAuthRequired)
        XCTAssertEqual(coordinator.links["sls"]?.first?.detail, "Authorize on SharedMac to auto-link")
    }
}
