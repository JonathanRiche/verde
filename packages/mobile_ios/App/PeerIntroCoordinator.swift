import Foundation

enum HostOwnership {
    static let owned = "owned"
    static let guest = "guest"
    static let unconfirmed = "unconfirmed"

    /// Fail closed: legacy or missing ownership is NEVER assumed to be owned.
    static func normalize(_ value: String?) -> String {
        switch value {
        case owned: return owned
        case guest: return guest
        default: return unconfirmed
        }
    }
}

struct PeerHostCandidate: Equatable {
    var hostID: String
    var label: String
    var ownership: String = HostOwnership.unconfirmed
    var paired: Bool
    var ready: Bool
}

struct PeerLinkSummary: Identifiable, Equatable {
    var id: String { "\(sourceHostID)->\(targetHostID)" }
    var sourceHostID: String
    var targetHostID: String
    var targetRuntimeID: String?
    var targetLabel: String
    var state: String
    var canReconnect: Bool
    var detail: String
}

/// Durable non-secret ledger entry; never stores tokens, grants, or credentials.
struct PeerLedgerEntry: Codable, Equatable {
    var source_runtime_id: String
    var target_runtime_id: String
    var target_label: String
    var state: String
    var attempts: Int = 0
    var next_retry_ms: Int64 = 0
    var updated_at_ms: Int64 = 0
}

struct PeerIntroLedger: Codable, Equatable {
    var version: Int = 1
    var entries: [PeerLedgerEntry] = []
}

protocol PeerIntroHostClient: AnyObject {
    func queryPeerIntro(hostID: String) async -> PeerIntroView?
    func fetchStatus(hostID: String) async -> PeerIntroStatus?
    func requestGrant(
        hostID: String,
        peerRuntimeID: String,
        peerLabel: String,
        preset: String?,
        forceReintroduce: Bool
    ) async -> PeerIntroGrant?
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
    ) async -> PeerIntroAccept?
    func clearGrant(hostID: String) async
}

/// Live adapter talking to each host's own `CoreHost` actor.
final class CorePeerIntroClient: PeerIntroHostClient {
    private let hostLookup: @MainActor (String) -> CoreHost?

    init(hostLookup: @escaping @MainActor (String) -> CoreHost?) {
        self.hostLookup = hostLookup
    }

    func queryPeerIntro(hostID: String) async -> PeerIntroView? {
        guard let host = await hostLookup(hostID) else { return nil }
        do {
            let data = try await host.query("peer_intro")
            return try JSONDecoder().decode(PeerIntroQuery.self, from: data).data
        } catch {
            return nil
        }
    }

    func fetchStatus(hostID: String) async -> PeerIntroStatus? {
        guard let host = await hostLookup(hostID) else { return nil }
        let intent = UUID().uuidString
        let ok = await sendAndWait(
            host: host,
            intent: intent,
            timeoutSeconds: 15,
            event: .peer_intro_status(EventPeerIntroStatus(now_ms: 0, wall_time_ms: 0, intent_id: intent))
        )
        guard ok, let status = await queryPeerIntro(hostID: hostID)?.status, status.intent_id == intent else {
            return nil
        }
        return status
    }

    func requestGrant(
        hostID: String,
        peerRuntimeID: String,
        peerLabel: String,
        preset: String?,
        forceReintroduce: Bool
    ) async -> PeerIntroGrant? {
        guard let host = await hostLookup(hostID) else { return nil }
        let intent = UUID().uuidString
        let ok = await sendAndWait(
            host: host,
            intent: intent,
            timeoutSeconds: 15,
            event: .peer_intro_grant(EventPeerIntroGrant(
                now_ms: 0,
                wall_time_ms: 0,
                intent_id: intent,
                peer_runtime_id: peerRuntimeID,
                peer_label: peerLabel,
                preset: preset,
                force_reintroduce: forceReintroduce
            ))
        )
        guard ok, let grant = await queryPeerIntro(hostID: hostID)?.grant, grant.intent_id == intent else {
            return nil
        }
        return grant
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
        guard let host = await hostLookup(hostID) else { return nil }
        let intent = UUID().uuidString
        let ok = await sendAndWait(
            host: host,
            intent: intent,
            timeoutSeconds: 25,
            event: .peer_intro_accept(EventPeerIntroAccept(
                now_ms: 0,
                wall_time_ms: 0,
                intent_id: intent,
                target_runtime_id: targetRuntimeID,
                target_instance_id: targetInstanceID,
                target_label: targetLabel,
                grant_id: grantID,
                pairing_token: pairingToken,
                expires_at_ms: expiresAtMs,
                endpoints: endpoints,
                force_reintroduce: forceReintroduce
            ))
        )
        guard ok, let accept = await queryPeerIntro(hostID: hostID)?.accept, accept.intent_id == intent else {
            return nil
        }
        return accept
    }

    func clearGrant(hostID: String) async {
        guard let host = await hostLookup(hostID) else { return }
        let intent = UUID().uuidString
        try? await host.send(.peer_intro_clear_grant(EventPeerIntroClearGrant(
            now_ms: 0,
            wall_time_ms: 0,
            intent_id: intent
        )))
    }

    private func sendAndWait(host: CoreHost, intent: String, timeoutSeconds: Int, event: Event) async -> Bool {
        do {
            try await host.send(event)
        } catch {
            return false
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        while ContinuousClock.now < deadline {
            if let data = try? await host.query("operations"),
               let op = (try? JSONDecoder().decode(OperationsQuery.self, from: data))?.data?.items.first(where: { $0.intent_id == intent }),
               op.state != "pending" {
                return op.state == "succeeded"
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return false
    }
}

/// Coordinates owner-authorized peer introductions across owned desktop hosts (`peer.introduce.v1`).
///
/// Phone credentials are never copied: each target host mints a short-lived, single-use scoped
/// grant that the initiator host exchanges directly for its own independent device credential.
@MainActor
final class PeerIntroCoordinator {
    static let ledgerKey = "ios/1/peer_intro"
    static let statePaired = "paired"
    static let stateRevoked = "revoked"
    static let stateBackoff = "backoff"
    static let stateWaiting = "waiting"
    static let stateUnsupported = "unsupported"
    static let stateHostAuthRequired = "host_auth_required"
    static let backoffMs: [Int64] = [30_000, 120_000, 600_000, 1_800_000]

    private let storage: SecureStorage
    private let client: PeerIntroHostClient
    private let nowMs: () -> Int64

    private(set) var links: [String: [PeerLinkSummary]] = [:]
    var onLinksChange: (([String: [PeerLinkSummary]]) -> Void)?

    private var loaded = false
    private var running = false
    private var pendingRequest: ([PeerHostCandidate], String?, String?)?
    private var ledger: [String: PeerLedgerEntry] = [:]

    init(
        storage: SecureStorage,
        client: PeerIntroHostClient,
        nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.storage = storage
        self.client = client
        self.nowMs = nowMs
    }

    private func pairKey(_ sourceRuntimeID: String, _ targetRuntimeID: String) -> String {
        "\(sourceRuntimeID)->\(targetRuntimeID)"
    }

    func reconcile(
        hosts: [PeerHostCandidate],
        forceSourceHostID: String? = nil,
        forceTargetKey: String? = nil
    ) async {
        if running {
            pendingRequest = (hosts, forceSourceHostID, forceTargetKey)
            return
        }
        running = true
        defer { running = false }

        var next: ([PeerHostCandidate], String?, String?)? = (hosts, forceSourceHostID, forceTargetKey)
        while let current = next {
            next = nil
            await reconcileOnce(
                hosts: current.0,
                forceSourceHostID: current.1,
                forceTargetKey: current.2
            )
            if let queued = pendingRequest {
                pendingRequest = nil
                next = queued
            }
        }
    }

    private func reconcileOnce(
        hosts: [PeerHostCandidate],
        forceSourceHostID: String?,
        forceTargetKey: String?
    ) async {
        let now = nowMs()
        let owned = hosts.filter { HostOwnership.normalize($0.ownership) == HostOwnership.owned && $0.paired }
        if owned.count < 2 {
            publish([:])
            return
        }
        guard ensureLoaded() else { return }

        struct HostSnapshot {
            let candidate: PeerHostCandidate
            let view: PeerIntroView?
            let status: PeerIntroStatus?
            let endpoints: [PeerIntroEndpoint]
            let ineligibleNonOwner: Bool
            let unsupported: Bool
        }

        var snapshots: [String: HostSnapshot] = [:]
        for host in owned {
            if !host.ready {
                snapshots[host.hostID] = HostSnapshot(
                    candidate: host,
                    view: nil,
                    status: nil,
                    endpoints: [],
                    ineligibleNonOwner: false,
                    unsupported: false
                )
                continue
            }
            guard let view = await client.queryPeerIntro(hostID: host.hostID) else {
                snapshots[host.hostID] = HostSnapshot(
                    candidate: host,
                    view: nil,
                    status: nil,
                    endpoints: [],
                    ineligibleNonOwner: false,
                    unsupported: false
                )
                continue
            }
            if !view.can_manage_devices {
                snapshots[host.hostID] = HostSnapshot(
                    candidate: host,
                    view: view,
                    status: nil,
                    endpoints: [],
                    ineligibleNonOwner: true,
                    unsupported: false
                )
                continue
            }
            if !view.supported {
                snapshots[host.hostID] = HostSnapshot(
                    candidate: host,
                    view: view,
                    status: nil,
                    endpoints: [],
                    ineligibleNonOwner: false,
                    unsupported: true
                )
                continue
            }
            let status = await client.fetchStatus(hostID: host.hostID)
            let merged = Self.mergeEndpoints(
                advertised: status?.endpoints ?? [],
                origin: view.origin,
                spkiSha256: view.spki_sha256
            )
            snapshots[host.hostID] = HostSnapshot(
                candidate: host,
                view: view,
                status: status,
                endpoints: merged,
                ineligibleNonOwner: false,
                unsupported: false
            )
        }

        var summaries: [String: [PeerLinkSummary]] = [:]
        var ledgerDirty = false

        for source in owned {
            guard let snapA = snapshots[source.hostID], !snapA.ineligibleNonOwner else { continue }
            var list: [PeerLinkSummary] = []

            for target in owned {
                if target.hostID == source.hostID { continue }
                guard let snapB = snapshots[target.hostID], !snapB.ineligibleNonOwner else { continue }

                let statusA = snapA.status
                let statusB = snapB.status
                if let a = statusA, let b = statusB, a.runtime_id == b.runtime_id { continue }

                if snapA.unsupported {
                    list.append(PeerLinkSummary(
                        sourceHostID: source.hostID,
                        targetHostID: target.hostID,
                        targetRuntimeID: statusB?.runtime_id,
                        targetLabel: target.label,
                        state: Self.stateUnsupported,
                        canReconnect: false,
                        detail: "Update Verde on \(source.label) to auto-link"
                    ))
                    continue
                }
                if snapB.unsupported {
                    list.append(PeerLinkSummary(
                        sourceHostID: source.hostID,
                        targetHostID: target.hostID,
                        targetRuntimeID: statusB?.runtime_id,
                        targetLabel: target.label,
                        state: Self.stateUnsupported,
                        canReconnect: false,
                        detail: "Update Verde on \(target.label) to auto-link"
                    ))
                    continue
                }

                guard let sA = statusA, let sB = statusB else {
                    let existing = statusA.flatMap { a in
                        ledger.values.first { $0.source_runtime_id == a.runtime_id && $0.target_label == target.label }
                    }
                    if let existing, existing.state == Self.stateRevoked {
                        list.append(PeerLinkSummary(
                            sourceHostID: source.hostID,
                            targetHostID: target.hostID,
                            targetRuntimeID: existing.target_runtime_id,
                            targetLabel: target.label,
                            state: Self.stateRevoked,
                            canReconnect: true,
                            detail: "Revoked on \(target.label)"
                        ))
                    } else if let existing, existing.state == Self.statePaired {
                        list.append(PeerLinkSummary(
                            sourceHostID: source.hostID,
                            targetHostID: target.hostID,
                            targetRuntimeID: existing.target_runtime_id,
                            targetLabel: target.label,
                            state: Self.statePaired,
                            canReconnect: false,
                            detail: "Linked with \(target.label)"
                        ))
                    } else {
                        list.append(PeerLinkSummary(
                            sourceHostID: source.hostID,
                            targetHostID: target.hostID,
                            targetRuntimeID: statusB?.runtime_id,
                            targetLabel: target.label,
                            state: Self.stateWaiting,
                            canReconnect: false,
                            detail: "Waiting for \(statusA == nil ? source.label : target.label)…"
                        ))
                    }
                    continue
                }

                if !sA.intro_authorized {
                    list.append(PeerLinkSummary(
                        sourceHostID: source.hostID,
                        targetHostID: target.hostID,
                        targetRuntimeID: sB.runtime_id,
                        targetLabel: target.label,
                        state: Self.stateHostAuthRequired,
                        canReconnect: false,
                        detail: "Authorize on \(source.label) to auto-link"
                    ))
                    continue
                }
                if !sB.intro_authorized {
                    list.append(PeerLinkSummary(
                        sourceHostID: source.hostID,
                        targetHostID: target.hostID,
                        targetRuntimeID: sB.runtime_id,
                        targetLabel: target.label,
                        state: Self.stateHostAuthRequired,
                        canReconnect: false,
                        detail: "Authorize on \(target.label) to auto-link"
                    ))
                    continue
                }

                let key = pairKey(sA.runtime_id, sB.runtime_id)
                let forced = forceSourceHostID == source.hostID &&
                    (forceTargetKey == sB.runtime_id || forceTargetKey == target.hostID)

                let alreadyPaired = sA.paired_peers.contains { $0.runtime_id == sB.runtime_id && !$0.revoked }
                if alreadyPaired {
                    ledger[key] = PeerLedgerEntry(
                        source_runtime_id: sA.runtime_id,
                        target_runtime_id: sB.runtime_id,
                        target_label: target.label,
                        state: Self.statePaired,
                        attempts: 0,
                        next_retry_ms: 0,
                        updated_at_ms: now
                    )
                    ledgerDirty = true
                    list.append(PeerLinkSummary(
                        sourceHostID: source.hostID,
                        targetHostID: target.hostID,
                        targetRuntimeID: sB.runtime_id,
                        targetLabel: target.label,
                        state: Self.statePaired,
                        canReconnect: false,
                        detail: "Linked with \(target.label)"
                    ))
                    continue
                }

                let revokedOnA = sA.revoked_peers.contains { $0.peer_runtime_id == sB.runtime_id }
                let revokedOnB = sB.revoked_peers.contains { $0.peer_runtime_id == sA.runtime_id }
                let prev = ledger[key]
                let revokedInLedger = prev?.state == Self.stateRevoked

                if !forced && (revokedOnA || revokedOnB || revokedInLedger) {
                    ledger[key] = PeerLedgerEntry(
                        source_runtime_id: sA.runtime_id,
                        target_runtime_id: sB.runtime_id,
                        target_label: target.label,
                        state: Self.stateRevoked,
                        attempts: 0,
                        next_retry_ms: 0,
                        updated_at_ms: now
                    )
                    ledgerDirty = true
                    list.append(PeerLinkSummary(
                        sourceHostID: source.hostID,
                        targetHostID: target.hostID,
                        targetRuntimeID: sB.runtime_id,
                        targetLabel: target.label,
                        state: Self.stateRevoked,
                        canReconnect: true,
                        detail: "Revoked on \(target.label)"
                    ))
                    continue
                }

                if !forced, let prev, prev.state == Self.stateBackoff, now < prev.next_retry_ms {
                    list.append(PeerLinkSummary(
                        sourceHostID: source.hostID,
                        targetHostID: target.hostID,
                        targetRuntimeID: sB.runtime_id,
                        targetLabel: target.label,
                        state: Self.stateBackoff,
                        canReconnect: true,
                        detail: "Retry queued for \(target.label)"
                    ))
                    continue
                }

                let peerLabel = sA.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? source.label : sA.label
                let grant = await client.requestGrant(
                    hostID: target.hostID,
                    peerRuntimeID: sA.runtime_id,
                    peerLabel: peerLabel,
                    preset: "full",
                    forceReintroduce: forced
                )

                var outcome: PeerLinkSummary
                if let grant {
                    if grant.status == "peer_revoked" {
                        ledger[key] = PeerLedgerEntry(
                            source_runtime_id: sA.runtime_id,
                            target_runtime_id: sB.runtime_id,
                            target_label: target.label,
                            state: Self.stateRevoked,
                            attempts: 0,
                            next_retry_ms: 0,
                            updated_at_ms: now
                        )
                        ledgerDirty = true
                        outcome = PeerLinkSummary(
                            sourceHostID: source.hostID,
                            targetHostID: target.hostID,
                            targetRuntimeID: sB.runtime_id,
                            targetLabel: target.label,
                            state: Self.stateRevoked,
                            canReconnect: true,
                            detail: "Revoked on \(target.label)"
                        )
                    } else if (grant.status == "issued" || grant.status == "granted"),
                              let grantID = grant.grant_id, !grantID.isEmpty,
                              let pairingToken = grant.pairing_token, !pairingToken.isEmpty {
                        let endpoints = Self.mergeEndpoints(
                            advertised: grant.endpoints.isEmpty ? snapB.endpoints : grant.endpoints,
                            origin: snapB.view?.origin,
                            spkiSha256: snapB.view?.spki_sha256
                        )
                        if endpoints.isEmpty {
                            recordBackoff(key: key, sourceRuntimeID: sA.runtime_id, targetRuntimeID: sB.runtime_id, targetLabel: target.label, prev: prev, now: now)
                            ledgerDirty = true
                            outcome = backoffSummary(sourceHostID: source.hostID, targetHostID: target.hostID, targetRuntimeID: sB.runtime_id, targetLabel: target.label)
                        } else {
                            let targetLabel = (grant.label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? grant.label! : target.label
                            let accept = await client.submitAccept(
                                hostID: source.hostID,
                                targetRuntimeID: sB.runtime_id,
                                targetInstanceID: grant.instance_id ?? sB.instance_id,
                                targetLabel: targetLabel,
                                grantID: grantID,
                                pairingToken: pairingToken,
                                expiresAtMs: grant.expires_at_ms,
                                endpoints: endpoints,
                                forceReintroduce: forced
                            )
                            switch accept?.status {
                            case "paired", "already_paired":
                                ledger[key] = PeerLedgerEntry(
                                    source_runtime_id: sA.runtime_id,
                                    target_runtime_id: sB.runtime_id,
                                    target_label: target.label,
                                    state: Self.statePaired,
                                    attempts: 0,
                                    next_retry_ms: 0,
                                    updated_at_ms: now
                                )
                                ledgerDirty = true
                                outcome = PeerLinkSummary(
                                    sourceHostID: source.hostID,
                                    targetHostID: target.hostID,
                                    targetRuntimeID: sB.runtime_id,
                                    targetLabel: target.label,
                                    state: Self.statePaired,
                                    canReconnect: false,
                                    detail: "Linked with \(target.label)"
                                )
                            case "peer_revoked":
                                ledger[key] = PeerLedgerEntry(
                                    source_runtime_id: sA.runtime_id,
                                    target_runtime_id: sB.runtime_id,
                                    target_label: target.label,
                                    state: Self.stateRevoked,
                                    attempts: 0,
                                    next_retry_ms: 0,
                                    updated_at_ms: now
                                )
                                ledgerDirty = true
                                outcome = PeerLinkSummary(
                                    sourceHostID: source.hostID,
                                    targetHostID: target.hostID,
                                    targetRuntimeID: sB.runtime_id,
                                    targetLabel: target.label,
                                    state: Self.stateRevoked,
                                    canReconnect: true,
                                    detail: "Revoked on \(target.label)"
                                )
                            default:
                                recordBackoff(key: key, sourceRuntimeID: sA.runtime_id, targetRuntimeID: sB.runtime_id, targetLabel: target.label, prev: prev, now: now)
                                ledgerDirty = true
                                outcome = backoffSummary(sourceHostID: source.hostID, targetHostID: target.hostID, targetRuntimeID: sB.runtime_id, targetLabel: target.label)
                            }
                        }
                    } else {
                        recordBackoff(key: key, sourceRuntimeID: sA.runtime_id, targetRuntimeID: sB.runtime_id, targetLabel: target.label, prev: prev, now: now)
                        ledgerDirty = true
                        outcome = backoffSummary(sourceHostID: source.hostID, targetHostID: target.hostID, targetRuntimeID: sB.runtime_id, targetLabel: target.label)
                    }
                } else {
                    recordBackoff(key: key, sourceRuntimeID: sA.runtime_id, targetRuntimeID: sB.runtime_id, targetLabel: target.label, prev: prev, now: now)
                    ledgerDirty = true
                    outcome = backoffSummary(sourceHostID: source.hostID, targetHostID: target.hostID, targetRuntimeID: sB.runtime_id, targetLabel: target.label)
                }

                // Always wipe the single-use grant from client_core memory immediately after handoff.
                await client.clearGrant(hostID: target.hostID)
                list.append(outcome)
            }
            summaries[source.hostID] = list
        }

        if ledgerDirty { persistLedger() }
        publish(summaries)
    }

    private func publish(_ value: [String: [PeerLinkSummary]]) {
        links = value
        onLinksChange?(value)
    }

    private func recordBackoff(
        key: String,
        sourceRuntimeID: String,
        targetRuntimeID: String,
        targetLabel: String,
        prev: PeerLedgerEntry?,
        now: Int64
    ) {
        let attempts = min((prev?.attempts ?? 0) + 1, 100)
        let idx = min(attempts - 1, Self.backoffMs.count - 1)
        ledger[key] = PeerLedgerEntry(
            source_runtime_id: sourceRuntimeID,
            target_runtime_id: targetRuntimeID,
            target_label: targetLabel,
            state: Self.stateBackoff,
            attempts: attempts,
            next_retry_ms: now + Self.backoffMs[idx],
            updated_at_ms: now
        )
    }

    private func backoffSummary(
        sourceHostID: String,
        targetHostID: String,
        targetRuntimeID: String,
        targetLabel: String
    ) -> PeerLinkSummary {
        PeerLinkSummary(
            sourceHostID: sourceHostID,
            targetHostID: targetHostID,
            targetRuntimeID: targetRuntimeID,
            targetLabel: targetLabel,
            state: Self.stateBackoff,
            canReconnect: true,
            detail: "Retry queued for \(targetLabel)"
        )
    }

    /// The saved record knows which links were revoked. False when it can't be read: nothing may be
    /// introduced and nothing saved over it; the next run reads it again.
    private func ensureLoaded() -> Bool {
        if loaded { return true }
        let raw: Data?
        do { raw = try storage.get(Self.ledgerKey) } catch { return false }
        if let raw, let decoded = try? JSONDecoder().decode(PeerIntroLedger.self, from: raw) {
            for entry in decoded.entries {
                ledger[pairKey(entry.source_runtime_id, entry.target_runtime_id)] = entry
            }
        }
        loaded = true
        return true
    }

    private func persistLedger() {
        let payload = PeerIntroLedger(version: 1, entries: Array(ledger.values))
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? storage.put(Self.ledgerKey, value: data)
    }

    static func mergeEndpoints(
        advertised: [PeerIntroEndpoint],
        origin: String?,
        spkiSha256: String?
    ) -> [PeerIntroEndpoint] {
        let trimmedOrigin = origin?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedOrigin = (trimmedOrigin?.isEmpty == false) ? trimmedOrigin : nil
        var result: [PeerIntroEndpoint] = []
        var sawDirectMatchingOrigin = false
        for ep in advertised {
            let epOrigin = ep.https_url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if ep.kind == "direct_https", let normalizedOrigin, epOrigin == normalizedOrigin {
                sawDirectMatchingOrigin = true
                if (ep.spki_sha256 == nil || ep.spki_sha256?.isEmpty == true),
                   let spkiSha256, !spkiSha256.isEmpty {
                    result.append(PeerIntroEndpoint(
                        kind: ep.kind,
                        https_url: ep.https_url,
                        wss_url: ep.wss_url,
                        spki_sha256: spkiSha256
                    ))
                } else {
                    result.append(ep)
                }
            } else {
                result.append(ep)
            }
        }
        if !sawDirectMatchingOrigin, let normalizedOrigin {
            result.append(PeerIntroEndpoint(
                kind: "direct_https",
                https_url: normalizedOrigin,
                wss_url: nil,
                spki_sha256: spkiSha256
            ))
        }
        return result
    }
}
