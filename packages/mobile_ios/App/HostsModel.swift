import Foundation
import Observation

struct SavedHost: Codable, Equatable {
    var id: String
    var label: String
    var ownership: String = HostOwnership.unconfirmed

    init(id: String, label: String, ownership: String = HostOwnership.unconfirmed) {
        self.id = id
        self.label = label
        self.ownership = HostOwnership.normalize(ownership)
    }

    private enum CodingKeys: String, CodingKey { case id, label, ownership }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        ownership = HostOwnership.normalize(try c.decodeIfPresent(String.self, forKey: .ownership))
    }
}

struct HostCatalog: Codable, Equatable {
    var hosts: [SavedHost]
    var active: String?
}

/// Unambiguous name for the generated core model (Foundation also defines `Operation`).
typealias CoreOperation = Operation

struct HostRow {
    var saved: SavedHost
    var view: HostView?
    var operation: Operation?
    var busy = false
    var fatal = false
}

/// Owns platform host identities and selection only. Every protocol action
/// (pairing, sign-out, forget, retry) belongs to that host's own core handle,
/// and runtime data is never merged across hosts.
@MainActor @Observable
final class HostsModel {
    static let catalogKey = "ios/1/hosts"
    static let maxHosts = 32
    /// Auth states whose local data is gone or going; the warm-start cache follows.
    static let wiped: Set<String> = ["unpaired", "signing_out", "signed_out"]
    /// Written by the I-03 single-host build; migrated into the catalog once.
    static let legacyDefaultsKey = "pairing.hostID"

    private(set) var catalog = HostCatalog(hosts: [], active: nil)
    private(set) var loading = true
    private(set) var busy = false
    var error: String?
    private(set) var pairing: String?
    private(set) var sessions: [String: PairingModel] = [:]
    private var intents: [String: String] = [:]
    /// The core's receipt for each host's last action here. Rows read this instead of the store's
    /// operations: those change with every check, and each list draws the rows.
    private var receipts: [String: Operation] = [:]
    private var acting: Set<String> = []
    private var cleared: Set<String> = []
    private var lastAutoReopen: [String: Date] = [:]
    private static let autoReopenCooldown: TimeInterval = 10
    private(set) var isForeground = false
    private(set) var networkState: NetworkState?
    private(set) var peerLinks: [String: [PeerLinkSummary]] = [:]
    private var pendingLink: String?
    private var began = false
    private var closed = false
    @ObservationIgnored private var peerIntro: PeerIntroCoordinator?
    @ObservationIgnored private var peerReconcileTask: Task<Void, Never>?
    /// Stale duplicates being forgotten, mapped to the live entry that replaces each.
    @ObservationIgnored private var retiring: [String: String] = [:]
    /// Hosts the user chose to forget, removed from the catalog once the core confirms its local deletes.
    @ObservationIgnored private var forgetting: Set<String> = []
    /// Browse/cache observers: the active host changed, or a host's store published.
    @ObservationIgnored var onActiveChange: (() -> Void)?
    @ObservationIgnored var onStoreChange: ((String) -> Void)?
    /// Push registration (I-10): a host's projection changed or the host was removed.
    @ObservationIgnored var onPushChange: ((String) -> Void)?
    /// Browser sign-in (`SignInModel`): a host's projection changed or the host was removed.
    @ObservationIgnored var onSignInChange: ((String) -> Void)?
    @ObservationIgnored var onSignInLink: ((String) -> Void)?

    private let storage: SecureStorage
    let cache: ViewCache?
    let downloads: DownloadCenter
    private let deviceLabel: String
    private let legacyID: () -> String?
    private let makeHost: (SavedHost, CoreViewStore) throws -> CoreHost

    init(storage: SecureStorage, cache: ViewCache?, deviceLabel: String,
         legacyID: @escaping () -> String? = { nil }, downloads: Downloads? = nil,
         makeHost: @escaping (SavedHost, CoreViewStore) throws -> CoreHost) {
        self.storage = storage
        self.cache = cache
        self.deviceLabel = deviceLabel
        self.legacyID = legacyID
        self.downloads = DownloadCenter(downloads)
        self.makeHost = makeHost
        let coordinator = PeerIntroCoordinator(
            storage: storage,
            client: CorePeerIntroClient { [weak self] id in self?.sessions[id]?.host }
        )
        coordinator.onLinksChange = { [weak self] updated in
            self?.peerLinks = updated
        }
        self.peerIntro = coordinator
    }

    static func live(deviceLabel: String) -> HostsModel {
        HostsModel(storage: KeychainStorage(), cache: ViewCache.live(), deviceLabel: deviceLabel,
                   legacyID: { UserDefaults.standard.string(forKey: legacyDefaultsKey) }, downloads: .shared) { saved, store in
            try CoreHost.live(hostID: saved.id, label: saved.label, httpsURL: nil, wssURL: nil, store: store, downloads: .shared)
        }
    }

    nonisolated static func validID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a) || $0 == 0x2d || $0 == 0x5f
        }
    }

    static func valid(_ value: HostCatalog) -> Bool {
        let ids = value.hosts.map(\.id)
        return value.hosts.count <= maxHosts && Set(ids).count == ids.count
            && value.hosts.allSatisfy { validID($0.id) && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.label.count <= 128 }
            && (value.active.map { ids.contains($0) } ?? true)
    }

    // MARK: Rows

    var active: String? { catalog.active }
    var rows: [HostRow] { catalog.hosts.map { makeRow($0) } }
    func row(_ id: String) -> HostRow? { catalog.hosts.first { $0.id == id }.map { makeRow($0) } }
    func session(_ id: String?) -> PairingModel? { id.flatMap { sessions[$0] } }

    private func makeRow(_ saved: SavedHost) -> HostRow {
        let session = sessions[saved.id]
        let intent = intents[saved.id]
        return HostRow(saved: saved, view: session?.row,
                       operation: receipts[saved.id].flatMap { $0.intent_id == intent ? $0 : nil },
                       busy: acting.contains(saved.id), fatal: session?.fatal ?? false)
    }

    // MARK: Catalog

    /// First load, once the app has its initial signals; later calls are no-ops.
    func begin() {
        guard !began else { return }
        began = true
        load()
    }

    func load() {
        guard loading, !closed else { return }
        busy = true
        error = nil
        do {
            let saved = try storage.get(Self.catalogKey)
            let value: HostCatalog
            if let saved {
                value = try JSONDecoder().decode(HostCatalog.self, from: saved)
            } else {
                // First launch after I-03 keeps that host's Keychain records; a fresh install gets one slot.
                let id = legacyID().flatMap { Self.validID($0) ? $0 : nil } ?? "primary"
                value = HostCatalog(hosts: [SavedHost(id: id, label: defaultHostLabel)], active: id)
            }
            guard Self.valid(value) else { throw StorageError(code: .io) }
            // Older catalogs can hold two entries with the same name (re-pairs were all "My host").
            let labelled = HostCatalog(hosts: disambiguateHostLabels(value.hosts), active: value.active)
            if saved == nil || labelled != value { try persist(labelled) } else { setCatalog(value) }
            loading = false
            downloads.hostsLoaded(labelled.hosts.map(\.id))
            labelled.hosts.forEach { open($0) }
        } catch {
            self.error = "Could not load saved hosts. Unlock your phone and retry."
        }
        busy = false
        if !loading, let link = pendingLink { pendingLink = nil; receiveLink(link) }
    }

    private func persist(_ value: HostCatalog) throws {
        try storage.put(Self.catalogKey, value: JSONEncoder().encode(value))
        setCatalog(value)
    }

    private func setCatalog(_ value: HostCatalog) {
        let changed = value.active != catalog.active
        catalog = value
        if changed { onActiveChange?() }
    }

    private func catalogAction(_ block: () throws -> Void) {
        guard !busy, !loading, !closed else { return }
        error = nil
        do { try block() } catch { self.error = "Could not save hosts. Unlock your phone and retry." }
    }

    @discardableResult
    func select(_ id: String) -> Bool {
        var saved = false
        catalogAction {
            guard catalog.hosts.contains(where: { $0.id == id }) else { return }
            try persist(HostCatalog(hosts: catalog.hosts, active: id))
            pairing = nil
            saved = true
        }
        return saved
    }

    /// Host-menu switch: selects the host (browse state, routes and caches follow
    /// `onActiveChange`) and opens its pairing sheet when it can't browse until paired or re-trusted.
    func choose(_ id: String) {
        guard let row = row(id), !row.busy, row.view?.auth_state != "signing_out" else { return }
        if row.fatal { reopen(id) }
        if catalog.active != id { guard select(id) else { return } }
        if let view = row.view, ["unpaired", "repair_required", "signed_out"].contains(view.auth_state) || view.trust_proposal != nil {
            pairing = id
        }
    }

    /// Local nickname only; existing core handles, endpoints and credentials stay intact.
    @discardableResult
    func rename(_ id: String, label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else { return false }
        var saved = false
        catalogAction {
            guard let index = catalog.hosts.firstIndex(where: { $0.id == id }) else { return }
            if catalog.hosts.contains(where: { $0.id != id && $0.label.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmed) == .orderedSame }) {
                error = "Another machine is already called \(trimmed)."
                return
            }
            var next = catalog
            next.hosts[index].label = trimmed
            try persist(next)
            saved = true
            onActiveChange?()
        }
        return saved
    }

    func add(label: String, link: String? = nil, ownership: String = HostOwnership.unconfirmed) {
        catalogAction {
            guard catalog.hosts.count < Self.maxHosts else {
                error = "Remove a host before adding another (32 host limit)."
                return
            }
            let trimmed = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(128))
            let saved = SavedHost(
                id: UUID().uuidString.lowercased(),
                label: uniqueHostLabel(trimmed.isEmpty ? defaultPairLabel(link: link, taken: []) : trimmed,
                                       taken: catalog.hosts.map(\.label)),
                ownership: HostOwnership.normalize(ownership)
            )
            try persist(HostCatalog(hosts: catalog.hosts + [saved], active: saved.id))
            pairing = saved.id
            open(saved)
            if let link, let session = sessions[saved.id] { Task { await session.receive(link) } }
        }
    }

    /// Marks a host as owned (eligible for automatic peer introductions) or shared/guest.
    func setOwnership(_ id: String, ownership: String) {
        let normalized = HostOwnership.normalize(ownership)
        catalogAction {
            guard let index = catalog.hosts.firstIndex(where: { $0.id == id }) else { return }
            var next = catalog
            next.hosts[index].ownership = normalized
            try persist(next)
            schedulePeerReconcile()
        }
    }

    /// Explicitly retries or clears a prior peer revocation between two owned hosts.
    func reconnectPeer(sourceHostID: String, targetKey: String) {
        guard !closed, !loading, let peerIntro else { return }
        let candidates = peerCandidates()
        Task {
            await peerIntro.reconcile(hosts: candidates, forceSourceHostID: sourceHostID, forceTargetKey: targetKey)
        }
    }

    private func peerCandidates() -> [PeerHostCandidate] {
        rows.map { row in
            let paired = row.view?.auth_state == "paired" && row.view?.trust_proposal == nil
            return PeerHostCandidate(
                hostID: row.saved.id,
                label: row.saved.label,
                ownership: HostOwnership.normalize(row.saved.ownership),
                paired: paired,
                ready: paired && row.view?.phase == "ready"
            )
        }
    }

    private func schedulePeerReconcile() {
        guard !closed, isForeground, !loading, let peerIntro else { return }
        let candidates = peerCandidates()
        let ownedPairedCount = candidates.filter { $0.ownership == HostOwnership.owned && $0.paired }.count
        if ownedPairedCount < 2 {
            if !peerLinks.isEmpty {
                peerReconcileTask?.cancel()
                peerReconcileTask = Task { await peerIntro.reconcile(hosts: candidates) }
            }
            return
        }
        peerReconcileTask?.cancel()
        peerReconcileTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled, !self.closed, self.isForeground, let peerIntro = self.peerIntro else { return }
            await peerIntro.reconcile(hosts: self.peerCandidates())
        }
    }

    /// Catalog removal is allowed only after the core confirms its secure-store deletes.
    func remove(_ id: String) {
        catalogAction {
            guard row(id)?.view?.auth_state == "signed_out" else { return }
            let remaining = catalog.hosts.filter { $0.id != id }
            let active = catalog.active == id ? remaining.first?.id : catalog.active
            try persist(HostCatalog(hosts: remaining, active: active))
            drop(id)
        }
    }

    private func drop(_ id: String) {
        retiring[id] = nil
        forgetting.remove(id)
        if let session = sessions.removeValue(forKey: id) { Task { await session.stop() } }
        intents[id] = nil
        acting.remove(id)
        cleared.remove(id)
        cache?.clear(id)
        downloads.hostRemoved(id)
        if pairing == id { pairing = nil }
        onPushChange?(id)
        onSignInChange?(id)
    }

    /// Re-pairing a host leaves the old entry for the same runtime behind with dead credentials.
    /// Forget it locally (its credential is unusable or redundant) and fold it into the live entry,
    /// so the list never shows two devices for one runtime.
    private func reconcileDuplicates() {
        guard !closed, !loading else { return }
        for dup in staleDuplicateHosts(rows, active: catalog.active, pairing: pairing)
        where retiring[dup.staleID] == nil && !forgetting.contains(dup.staleID) {
            guard let session = sessions[dup.staleID] else { continue }
            let id = dup.staleID
            retiring[id] = dup.keeperID
            Task {
                await session.start()
                // Still loading its stored records: the next store change tries again.
                guard let host = session.host else { retiring[id] = nil; return }
                do {
                    try await host.send(.forget_host(EventForgetHost(now_ms: 0, wall_time_ms: 0,
                                                                     intent_id: UUID().uuidString, host_id: id)))
                } catch { retiring[id] = nil }
            }
        }
    }

    /// "Forget this host": removes the pairing from this device only. The core deletes its credential,
    /// host trust and cached data without contacting the host (which may keep listing this device until
    /// it is revoked on the desktop), then the entry leaves the catalog. Works offline.
    func forget(_ id: String) {
        guard !closed, !loading, let row = row(id) else { return }
        if row.view?.auth_state == "signed_out" { remove(id); return }
        guard !row.fatal, !row.busy, row.view?.auth_state != "signing_out", retiring[id] == nil, !forgetting.contains(id),
              let session = sessions[id] else { return }
        forgetting.insert(id)
        Task {
            await session.start()
            guard let host = session.host else { forgetting.remove(id); return }
            do {
                try await host.send(.forget_host(EventForgetHost(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString, host_id: id)))
            } catch CoreBridgeError.rejected {
                forgetting.remove(id)
                error = "This host is still loading or finishing an action. Try again shortly."
            } catch {
                forgetting.remove(id)
            }
        }
    }

    /// The core confirmed the entry's local deletes: drop it and hand its place to the keeper, if any.
    private func finishRetire(_ id: String) {
        let keeperID = retiring[id]
        guard keeperID != nil || forgetting.contains(id), !closed, !loading,
              let stale = catalog.hosts.first(where: { $0.id == id }) else { return }
        var hosts = catalog.hosts.filter { $0.id != id }
        if let keeperID, let index = hosts.firstIndex(where: { $0.id == keeperID }) {
            let others = hosts.filter { $0.id != keeperID }.map(\.label)
            let merged = mergedHostLabel(keeper: hosts[index].label, keeperOrigin: sessions[keeperID]?.row?.https_url,
                                         stale: stale.label, staleOrigin: sessions[id]?.row?.https_url)
            hosts[index].label = uniqueHostLabel(merged, taken: others)
        }
        let keeperActive = keeperID.flatMap { keeper in hosts.contains(where: { $0.id == keeper }) ? keeper : nil }
        let active = catalog.active == id ? (keeperActive ?? hosts.first?.id) : catalog.active
        do {
            try persist(HostCatalog(hosts: hosts, active: active))
        } catch {
            retiring[id] = nil
            forgetting.remove(id)
            self.error = "Could not save hosts. Unlock your phone and retry."
            return
        }
        drop(id)
        // The keeper's label may have changed; browse and lists re-read names like after a rename.
        onActiveChange?()
    }

    func showPairing(_ id: String?) { pairing = id }

    // MARK: Sessions and signals

    private func open(_ saved: SavedHost) {
        guard sessions[saved.id] == nil else { return }
        let store = CoreViewStore()
        let id = saved.id
        let makeHost = self.makeHost
        let session = PairingModel(deviceLabel: deviceLabel, store: store) { store in try makeHost(saved, store) }
        session.onSignInLink = { [weak self] link in self?.onSignInLink?(link) }
        store.onApply = { [weak self] in self?.storeChanged(id) }
        store.onDownloads = { [weak self, weak store] in self?.downloads.changed(id, store?.downloads) }
        sessions[id] = session
        // Queued behind `start`: network first, then the current foreground state.
        if let networkState { session.network(networkState) }
        session.foreground(isForeground)
        Task { await session.start() }
        if isForeground { reportClientInfo([session]) }
    }

    private func storeChanged(_ id: String) {
        guard let session = sessions[id] else { return }
        let receipt = intents[id].flatMap { intent in session.store.operations?.data?.items.first { $0.intent_id == intent } }
        let known = receipts[id]
        if receipt?.intent_id != known?.intent_id || receipt?.state != known?.state || receipt?.error?.code != known?.error?.code {
            receipts[id] = receipt
        }
        if let state = session.row?.auth_state {
            // Local removal or a missing credential retires this host's warm-start cache.
            if Self.wiped.contains(state) {
                if !cleared.contains(id) {
                    cleared.insert(id)
                    cache?.clear(id)
                    MediaPreviewStore.shared.clear(host: id)
                    session.questions.reset()
                    session.questionAction = nil
                    session.questionContext = nil
                }
            } else if state == "paired" {
                cleared.remove(id)
                if session.row?.phase == "ready" { schedulePeerReconcile() }
            }
        }
        downloads.hostChanged(id, auth: session.row?.auth_state, host: session.host)
        if session.awaitingSubmit { Task { await session.submitPending() } }
        onStoreChange?(id)
        onPushChange?(id)
        onSignInChange?(id)
        if session.row?.auth_state == "signed_out" && (retiring[id] != nil || forgetting.contains(id)) { finishRetire(id) } else { reconcileDuplicates() }
    }

    /// Pairing links (scanned, pasted, universal or custom-scheme) go to the host
    /// being paired, else to a new host slot.
    func receiveLink(_ link: String) {
        guard !closed else { return }
        // A browser sign-in code is never a pairing link.
        if isSignInLink(link) { onSignInLink?(link); return }
        if loading { pendingLink = link; return }
        let id = pairing ?? catalog.active
        if let id, let session = sessions[id], !session.complete {
            pairing = id
            Task { await session.receive(link) }
            // The first-launch slot is "My host"; name it after the machine it is pairing with.
            if catalog.hosts.first(where: { $0.id == id })?.label == defaultHostLabel {
                let name = defaultPairLabel(link: link, taken: catalog.hosts.filter { $0.id != id }.map(\.label))
                if name != defaultHostLabel { rename(id, label: name) }
            }
        } else {
            add(label: defaultPairLabel(link: link, taken: catalog.hosts.map(\.label)), link: link)
        }
    }

    func open(url: URL) {
        guard PairingInput.routes(url) else { return }
        receiveLink(url.absoluteString)
    }

    /// Replaces a dead/fatal session handle with a fresh CoreHost so Retry/foreground/network
    /// recovery never requires force-closing the app.
    @discardableResult
    func reopen(_ id: String) -> Bool {
        guard !closed, let saved = catalog.hosts.first(where: { $0.id == id }) else { return false }
        let old = sessions.removeValue(forKey: id)
        if let old { Task { await old.stop() } }
        intents[id] = nil
        acting.remove(id)
        open(saved)
        onStoreChange?(id)
        if catalog.active == id { onActiveChange?() }
        return true
    }

    private func recoverAllHosts() {
        guard !closed, !loading, isForeground, networkState?.available != false else { return }
        let now = Date()
        for saved in catalog.hosts {
            let id = saved.id
            guard let row = row(id) else { continue }
            if row.fatal || sessions[id] == nil {
                if let last = lastAutoReopen[id], now.timeIntervalSince(last) < Self.autoReopenCooldown { continue }
                lastAutoReopen[id] = now
                reopen(id)
                continue
            }
            guard let view = row.view, view.auth_state == "paired", view.trust_proposal == nil, !view.update_required else { continue }
            let store = sessions[id]?.store
            let hasSyncError = store?.home?.data?.error != nil || store?.workspaces?.data?.error != nil
            let recoverableFailure = view.phase == "failed" && view.error?.code != "repair_required"
            let stalledOrBackoff = view.phase == "reconnecting" || view.retry_at_ms != nil
                || (view.phase == "ready" && (view.sync_state == "stale" || hasSyncError))
            if recoverableFailure || stalledOrBackoff {
                retry(id)
            }
        }
    }

    func foreground(_ active: Bool) {
        let returning = active && !isForeground
        isForeground = active
        sessions.values.forEach { $0.foreground(active) }
        if returning { reportClientInfo(Array(sessions.values)) }
        if active {
            recoverAllHosts()
            schedulePeerReconcile()
        }
    }

    /// Hands each host's core this app's troubleshooting record (`ClientInfoReporter`).
    private func reportClientInfo(_ targets: [PairingModel]) {
        guard !targets.isEmpty else { return }
        Task { let event = await ClientInfoReporter.event(); targets.forEach { $0.clientInfo(event) } }
    }

    /// Ends every host's background grace hold now (the app is about to be suspended).
    func endGrace() async {
        for session in sessions.values { await session.endGrace() }
    }

    func network(_ state: NetworkState) {
        networkState = state
        sessions.values.forEach { $0.network(state) }
        if state.available {
            recoverAllHosts()
            schedulePeerReconcile()
        }
    }

    // MARK: Host actions

    func signOut(_ id: String, forget: Bool = false) {
        action(id) { host, intent in
            try await host.send(forget
                ? .forget_host(EventForgetHost(now_ms: 0, wall_time_ms: 0, intent_id: intent, host_id: id))
                : .sign_out(EventSignOut(now_ms: 0, wall_time_ms: 0, intent_id: intent, host_id: id)))
        }
    }

    /// Also retries a failed local delete: the core resumes deletion without repeating revoke.
    /// If the host's core handle died (`row.fatal`), recreates a fresh session without relaunching.
    func retry(_ id: String) {
        guard !closed, let row = row(id), !row.busy else { return }
        if row.fatal || sessions[id] == nil {
            reopen(id)
            return
        }
        action(id, reopenOnFailure: true) { host, intent in
            try await host.send(.retry_connection(EventRetryConnection(now_ms: 0, wall_time_ms: 0, intent_id: intent)))
        }
    }

    private func action(_ id: String, reopenOnFailure: Bool = false, _ block: @escaping (CoreHost, String) async throws -> Void) {
        guard !closed, let row = row(id), !row.busy, row.operation?.state != "pending", !row.fatal,
              let session = sessions[id] else { return }
        let intent = UUID().uuidString
        intents[id] = intent
        acting.insert(id)
        Task {
            defer { acting.remove(id) }
            await session.start()
            guard let host = session.host else {
                if reopenOnFailure { reopen(id) }
                return
            }
            do { try await block(host, intent) }
            catch CoreBridgeError.rejected { error = "This host is still loading or finishing an action. Try again shortly." }
            catch {
                if reopenOnFailure { reopen(id) }
            }
        }
    }

    func close() async {
        closed = true
        pendingLink = nil
        peerReconcileTask?.cancel()
        peerReconcileTask = nil
        let all = Array(sessions.values)
        sessions.removeAll()
        for session in all { await session.stop() }
    }
}

extension HostsModel: PushHosts {
    var pushCatalogLoaded: Bool { !loading }
    var pushHostIDs: [String] { catalog.hosts.map(\.id) }
    func pushView(_ id: String) -> HostView? { sessions[id]?.row }

    /// Receipts are read from the actor; the X25519 key seed and capability exist only in
    /// this event and the core's secure-store record.
    func pushRegister(_ id: String, sendToken: String, keySeed: String) async -> Bool {
        guard !closed, let host = sessions[id]?.host else { return false }
        let intent = UUID().uuidString
        do {
            try await host.send(.push_register(EventPushRegister(now_ms: 0, wall_time_ms: 0, intent_id: intent,
                platform: "ios", send_token: sendToken, key_seed_base64: keySeed)))
        } catch { return false }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            if let data = try? await host.query("operations"),
               let op = (try? JSONDecoder().decode(OperationsQuery.self, from: data))?.data?.items.first(where: { $0.intent_id == intent }),
               op.state != "pending" {
                return op.state == "succeeded"
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }
}

func hostStatus(_ row: HostRow) -> String {
    if row.fatal { return "Connection unavailable — tap Retry" }
    guard let view = row.view, view.auth_state != "loading" else { return "Loading" }
    if view.auth_state == "signed_out" { return "Signed out" }
    if view.auth_state == "signing_out" { return "Removing local data" }
    if view.auth_state == "repair_required" { return "Pair again — device authorization needs renewal" }
    if view.trust_proposal != nil { return "Review host identity" }
    if view.update_required { return "Update required" }
    if view.auth_state == "unpaired" { return "Not paired" }
    if view.phase == "ready" { return "Connected" }
    // A reconnect keeps the steady label until the core's notice (~2 s into a foreground outage).
    if !view.connection_notice { return view.sync_state == "ready" || view.sync_state == "stale" ? "Connected" : "Connecting" }
    if view.connection == "failed" || view.connection == "reconnecting" { return "Unreachable — is Tailscale on?" }
    if view.connection == "offline" { return "Offline" }
    return "Reconnecting"
}

let forgetHostAction = "Forget this host"
func forgetHostTitle(_ name: String) -> String { "Forget \(name)?" }
/// Same words as Android (`forgetHostMessage`): what Forget removes, and that the host isn't signed out.
func forgetHostMessage(_ device: String) -> String {
    "This removes the pairing from this \(device): its credential, host trust and cached chats. "
        + "It doesn't sign out on the host, so this \(device) may stay listed there until you revoke it on the desktop. "
        + "You can pair again any time."
}
/// Forget works offline and for any pairing state except mid-removal or while the core handle is down.
func canForgetHost(_ row: HostRow) -> Bool {
    guard let view = row.view else { return false }
    return !["loading", "signing_out"].contains(view.auth_state) && !row.busy && row.operation?.state != "pending" && !row.fatal
}
