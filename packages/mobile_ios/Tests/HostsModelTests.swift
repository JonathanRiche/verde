import XCTest
@testable import VerdeApp

/// Stand-in for the core's lifecycle and sign-out/forget/retry behaviour. Every
/// batch invalidates `hosts`; secure-store deletes round-trip through the real
/// CoreHost effect executor and HostScopedStorage.
private final class HostsCore: HostCore {
    let saved: SavedHost
    let events = EventLog()
    private let lock = NSLock()
    private var row: HostView
    private var op: CoreOperation?
    private var record = "credential"
    private var sequence = 0
    private var started = false
    private let offline: Bool
    private let holdDelete: Bool
    var rejectRetry = false

    init(_ saved: SavedHost, offline: Bool, revoked: Bool, holdDelete: Bool) {
        self.saved = saved
        self.offline = offline
        self.holdDelete = holdDelete
        row = hostView(saved.id, saved.label, phase: offline ? "failed" : "ready", auth: revoked ? "repair_required" : "paired")
    }

    func handle(_ bytes: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        var effects: [Effect] = []
        func next() -> String { sequence += 1; return "e\(sequence)" }
        func delete() {
            effects.append(.secure_store_delete(EffectSecureStoreDelete(effect_id: next(), generation: "1",
                key: "vc/1/\(saved.id)/\(record)")))
        }
        func wipe(_ intent: String) {
            op = CoreOperation(intent_id: intent, state: "pending", error: nil)
            row.auth_state = "signing_out"
            row.error = nil
            if !holdDelete { delete() }
        }
        switch event {
        case .start:
            guard !started else { throw CoreBridgeError.status(4) }
            started = true
        case .foreground, .background, .network_changed:
            guard started else { throw CoreBridgeError.status(4) }
            if case .foreground = event { row.lifecycle = .foreground }
            if case .background = event { row.lifecycle = .background }
        case .sign_out(let e):
            XCTAssertEqual(e.host_id, saved.id)
            if offline {
                op = CoreOperation(intent_id: e.intent_id, state: "uncertain", error: LocalError(domain: "auth",
                    code: "sign_out_unconfirmed", message: "", retryable: true))
            } else { wipe(e.intent_id) }
        case .forget_host(let e):
            XCTAssertEqual(e.host_id, saved.id)
            wipe(e.intent_id)
        case .retry_connection(let e):
            if rejectRetry { throw CoreBridgeError.status(5) }
            if op?.error?.code == "sign_out_delete_failed" { wipe(e.intent_id) }
        case .timer_fired(let e) where e.timer_id == "delete":
            delete()
        case .secure_store_done(let e):
            if e.error != nil {
                op?.state = "failed"
                op?.error = LocalError(domain: "storage", code: "sign_out_delete_failed", message: "", retryable: true)
            } else if record == "credential" {
                record = "profile"
                delete()
            } else {
                record = "credential"
                row.auth_state = "signed_out"
                op?.state = "succeeded"
                op?.error = nil
            }
        default: break
        }
        events.append(event)
        effects.append(.state_changed(EffectStateChanged(effect_id: next(), generation: "1",
            revision: String(sequence), scopes: ["hosts", "operations"])))
        return try encoded(EffectBatch(api_version: 1, revision: String(sequence), effects: effects))
    }

    func query(_ selector: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if selector == "operations" {
            return try encoded(OperationsQuery(api_version: 1, revision: String(sequence),
                data: OperationsView(items: op.map { [$0] } ?? []), error: nil))
        }
        return try encoded(HostsQuery(api_version: 1, revision: String(sequence),
            data: HostsView(items: [row], operations: op.map { [$0] } ?? []), error: nil))
    }

    func close() {}
}

@MainActor
final class HostsModelTests: XCTestCase {
    private var storage = MemoryStorage()
    private var cores: [HostsCore] = []
    private var coreHosts: [String: CoreHost] = [:]
    private var models: [HostsModel] = []
    private var offline = false
    private var revoked = false
    private var holdDelete = false
    private var legacy: String?

    override func tearDown() async throws {
        for model in models { await model.close() }
        models = []
        cores = []
        coreHosts = [:]
    }

    private func seed() throws {
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Alpha"),
            SavedHost(id: "beta", label: "Beta")], active: "alpha")))
        for id in ["alpha", "beta"] { for record in ["credential", "profile"] { storage.set("vc/1/\(id)/\(record)", Data("fixture".utf8)) } }
    }

    private func core(_ id: String) -> HostsCore { cores.last { $0.saved.id == id }! }

    private func launch(waitReady: Bool = true) async throws -> HostsModel {
        let storage = self.storage
        let legacy = self.legacy
        let model = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone", legacyID: { legacy }) { [unowned self] saved, store in
            let fake = HostsCore(saved, offline: self.offline, revoked: self.revoked, holdDelete: self.holdDelete)
            self.cores.append(fake)
            let host = CoreHost(core: fake, store: store, transport: NullTransport(),
                                storage: HostScopedStorage(base: storage, hostID: saved.id))
            self.coreHosts[saved.id] = host
            return host
        }
        models.append(model)
        model.foreground(true)
        model.network(NetworkState(available: true, id: "net-1"))
        model.begin()
        if waitReady {
            try await waitUntil("hosts ready") { !model.loading && model.rows.allSatisfy { $0.view?.lifecycle == .foreground } }
        }
        return model
    }

    private func catalog() throws -> HostCatalog {
        try JSONDecoder().decode(HostCatalog.self, from: XCTUnwrap(storage.values[HostsModel.catalogKey]))
    }

    func testListsIndependentHostsSwitchesAndRestoresSelection() async throws {
        try seed()
        let model = try await launch()
        XCTAssertEqual(model.rows.map(\.saved.label), ["Alpha", "Beta"])
        XCTAssertEqual(hostStatus(try XCTUnwrap(model.row("alpha"))), "Connected")
        model.select("beta")
        XCTAssertEqual(model.active, "beta")
        XCTAssertEqual(try catalog().active, "beta")
        await model.close()
        let restored = try await launch()
        XCTAssertEqual(restored.active, "beta")
        XCTAssertEqual(restored.rows.count, 2)
    }

    func testSignOutIsHostScopedAndRemovalWaitsForDeleteAcknowledgements() async throws {
        try seed()
        holdDelete = true
        let model = try await launch()
        model.signOut("alpha")
        try await waitUntil("signing out") { model.row("alpha")?.view?.auth_state == "signing_out" }
        XCTAssertEqual(hostStatus(try XCTUnwrap(model.row("alpha"))), "Removing local data")
        model.remove("alpha")
        XCTAssertEqual(model.rows.count, 2)
        XCTAssertNotNil(storage.values["vc/1/alpha/credential"])
        XCTAssertEqual(core("beta").events.count { if case .sign_out = $0 { return true }; return false }, 0)
        // Release the held credential deletion deterministically rather than racing a wall-clock timer.
        try await coreHosts["alpha"]?.send(.timer_fired(EventTimerFired(now_ms: 0, wall_time_ms: 0, timer_id: "delete", generation: "1")))
        try await waitUntil("signed out") { model.row("alpha")?.view?.auth_state == "signed_out" }
        XCTAssertNil(storage.values["vc/1/alpha/credential"])
        XCTAssertNil(storage.values["vc/1/alpha/profile"])
        XCTAssertNotNil(storage.values["vc/1/beta/credential"])
        model.remove("alpha")
        XCTAssertEqual(model.rows.map(\.saved.id), ["beta"])
        XCTAssertEqual(model.active, "beta")
        XCTAssertEqual(try catalog().hosts.map(\.id), ["beta"])
    }

    func testDeleteFailureRetriesThroughCoreWithoutRepeatingRevoke() async throws {
        try seed()
        let model = try await launch()
        storage.fail(delete: true)
        model.signOut("alpha")
        try await waitUntil("delete failed") { model.row("alpha")?.operation?.error?.code == "sign_out_delete_failed" }
        XCTAssertNotEqual(model.row("alpha")?.view?.auth_state, "signed_out")
        storage.fail()
        try await waitUntil("action settled") { model.row("alpha")?.busy == false }
        model.retry("alpha")
        try await waitUntil("signed out") { model.row("alpha")?.view?.auth_state == "signed_out" }
        XCTAssertEqual(core("alpha").events.count { if case .sign_out = $0 { return true }; return false }, 1)
        XCTAssertEqual(core("alpha").events.count { if case .retry_connection = $0 { return true }; return false }, 1)
    }

    func testCatalogReadFailureDoesNotEraseHostsAndCanRetry() async throws {
        try seed()
        storage.fail(read: true)
        let model = try await launch(waitReady: false)
        XCTAssertTrue(model.loading)
        XCTAssertNotNil(model.error)
        XCTAssertTrue(storage.deletes.isEmpty)
        storage.fail()
        model.load()
        XCTAssertFalse(model.loading)
        XCTAssertEqual(model.rows.count, 2)
        XCTAssertNotNil(storage.values["vc/1/alpha/credential"])
    }

    func testLegacySingleHostMigratesIntoCatalog() async throws {
        legacy = "0f8fad5b-d9cb-469f-a165-70867728950e"
        let model = try await launch()
        XCTAssertEqual(model.rows.map(\.saved.id), ["0f8fad5b-d9cb-469f-a165-70867728950e"])
        XCTAssertEqual(try catalog().active, "0f8fad5b-d9cb-469f-a165-70867728950e")
    }

    func testCatalogValidationAndScopedStorage() throws {
        XCTAssertTrue(HostsModel.validID("abc_DEF-123"))
        XCTAssertFalse(HostsModel.validID(""))
        XCTAssertFalse(HostsModel.validID("a/b"))
        XCTAssertFalse(HostsModel.validID(String(repeating: "a", count: 129)))
        XCTAssertFalse(HostsModel.valid(HostCatalog(hosts: [SavedHost(id: "a", label: "A"), SavedHost(id: "a", label: "B")], active: nil)))
        XCTAssertFalse(HostsModel.valid(HostCatalog(hosts: [SavedHost(id: "a", label: " ")], active: nil)))
        XCTAssertFalse(HostsModel.valid(HostCatalog(hosts: [SavedHost(id: "a", label: "A")], active: "b")))
        XCTAssertFalse(HostsModel.valid(HostCatalog(hosts: (0...32).map { SavedHost(id: "h\($0)", label: "H") }, active: nil)))

        let base = MemoryStorage()
        let scoped = HostScopedStorage(base: base, hostID: "alpha")
        try scoped.put("vc/1/alpha/credential", value: Data([1]))
        XCTAssertEqual(try scoped.get("vc/1/alpha/credential"), Data([1]))
        for key in ["vc/1/beta/credential", "vc/1/alphabet/credential", HostsModel.catalogKey] {
            XCTAssertThrowsError(try scoped.put(key, value: Data([2])))
            XCTAssertThrowsError(try scoped.get(key))
            XCTAssertThrowsError(try scoped.delete(key))
        }
        XCTAssertEqual(base.values.keys.sorted(), ["vc/1/alpha/credential"])
    }
}
