import XCTest
@testable import VerdeApp

private let NOW: Int64 = 1_700_000_100_000

/// Minimal stand-in for the core's sync and sign-out behaviour: syncing completes
/// through a real `set_timer` → `timer_fired` round-trip and invalidates hosts/home/workspaces.
private final class BrowseCore: HostCore {
    let saved: SavedHost
    private let lock = NSLock()
    private var row: HostView
    private var synced = false
    private var sequence = 0

    init(_ saved: SavedHost) {
        self.saved = saved
        row = hostView(saved.id, saved.label, phase: "idle")
    }

    func handle(_ bytes: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        var effects: [Effect] = []
        func next() -> String { sequence += 1; return "e\(sequence)" }
        switch event {
        case .foreground:
            row.lifecycle = .foreground
            if row.auth_state == "paired" {
                row.phase = "connecting"
                row.sync_state = synced ? "stale" : "loading"
                effects.append(.set_timer(EffectSetTimer(effect_id: next(), generation: "1", timer_id: "sync", delay_ms: 10, purpose: "test")))
            }
        case .timer_fired(let e):
            if e.timer_id == "sync", row.phase == "connecting" { synced = true; row.phase = "ready"; row.sync_state = "ready" }
        case .sign_out:
            synced = false
            row.auth_state = "signed_out"; row.phase = "disabled"; row.sync_state = "empty"
        default: break
        }
        effects.append(.state_changed(EffectStateChanged(effect_id: next(), generation: "1", revision: String(sequence),
            scopes: ["hosts", "home", "workspaces"])))
        return try encoded(EffectBatch(api_version: 1, revision: String(sequence), effects: effects))
    }

    func query(_ selector: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let revision = String(sequence)
        switch selector {
        case "home":
            var home = K09.homeLive
            home.revision = revision
            if !synced {
                home.data = HomeView(items: [], loading: row.sync_state == "loading", stale: false, incomplete_scopes: [], error: nil)
            }
            return try encoded(home)
        case "workspaces":
            var workspaces = K09.workspacesLive
            workspaces.revision = revision
            if !synced {
                workspaces.data = WorkspacesView(items: [], loading: row.sync_state == "loading", stale: false, error: nil,
                    history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil))
            }
            return try encoded(workspaces)
        default:
            return try encoded(HostsQuery(api_version: 1, revision: revision, data: HostsView(items: [row], operations: []), error: nil))
        }
    }

    func close() {}
}

@MainActor
final class BrowseTests: XCTestCase {
    private var storage = MemoryStorage()
    private var directory: URL!
    private var cache: ViewCache!
    private var hosts: HostsModel!
    private var browse: BrowseModel!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("browse-\(UUID().uuidString)")
        cache = ViewCache(directory: directory, keys: MemoryStorage())
    }

    override func tearDown() async throws {
        await hosts?.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func launch() throws {
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Studio")], active: "alpha")))
        let hosts = HostsModel(storage: storage, cache: cache, deviceLabel: "Test phone") { [unowned self] saved, store in
            CoreHost(core: BrowseCore(saved), store: store, transport: NullTransport(),
                     storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        self.hosts = hosts
        browse = BrowseModel(hosts: hosts, cache: cache, wallClock: { NOW }, saveInterval: 0.05)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
    }

    func testSignOutClearsCachedAndShownViews() async throws {
        try launch()
        try await waitUntil("live home") { browse.state.home?.items.isEmpty == false }
        try await waitUntil("cache saved") { cache.load("alpha") != nil }
        hosts.signOut("alpha")
        try await waitUntil("signed out") { hosts.row("alpha")?.view?.auth_state == "signed_out" }
        XCTAssertNil(cache.load("alpha"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("alpha.views").path))
        XCTAssertNil(browse.state.home)
        XCTAssertNil(browse.state.workspaces)
        XCTAssertTrue(needsPairing(browse.state))
        XCTAssertNil(browseBanner(browse.state, NOW))
    }
}
