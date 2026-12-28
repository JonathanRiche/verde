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
            if !synced {
                home.data = HomeView(items: [], loading: row.sync_state == "loading", stale: false, incomplete_scopes: [], error: nil)
            }
            return try answer(revision, home.data)
        case "workspaces":
            var workspaces = K09.workspacesLive
            if !synced {
                workspaces.data = WorkspacesView(items: [], loading: row.sync_state == "loading", stale: false, error: nil,
                    history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil))
            }
            return try answer(revision, workspaces.data)
        default:
            return try encoded(HostsQuery(api_version: 1, revision: revision, data: HostsView(items: [row], operations: []), error: nil))
        }
    }

    func close() {}
}

/// As the core writes it: the revision first, then the data, always in the same order.
private func answer<T: Encodable>(_ revision: String, _ data: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return try Data(#"{"api_version":1,"revision":"\#(revision)","data":"#.utf8) + encoder.encode(data) + Data(#","error":null}"#.utf8)
}

@MainActor
final class BrowseTests: XCTestCase {
    private var storage = MemoryStorage()
    private var directory: URL!
    private var cache: ViewCache!
    private var hosts: HostsModel!
    private var browse: BrowseModel!
    private var revision = 0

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

    func testUnchangedListsAreNotDrawnOrSavedAgain() async throws {
        try launch()
        try await waitUntil("cache saved") { cache.load("alpha") != nil }
        let session = try XCTUnwrap(hosts.session("alpha"))
        let host = try XCTUnwrap(session.host)
        let revision = try XCTUnwrap(session.store.workspaces?.revision)
        let file = directory.appendingPathComponent("alpha.views")
        // Every save seals the copy anew, so the bytes tell whether there was one.
        let saved = try Data(contentsOf: file)
        for _ in 0..<3 {
            let seq = session.store.currentApplySeq
            try await host.send(.retry_connection(EventRetryConnection(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString)))
            try await waitUntil("published") { session.store.currentApplySeq > seq }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(session.store.workspaces?.revision, revision)
        XCTAssertEqual(try Data(contentsOf: file), saved)
    }

    private func publish<T: Encodable>(_ selector: String, _ data: T) throws {
        revision += 1
        try XCTUnwrap(hosts.session("alpha")).store.apply([selector: answer("t\(revision)", data)])
    }

    /// What the chat list draws, read the way it reads it.
    private func row(_ thread: String) -> (entry: ChatListEntry, needs: Bool, running: Bool)? {
        let list = mergeChatList(deviceSlices(browse), filter: ChatListFilter(), recentLimit: .max)
        if let entry = list.needs.first(where: { $0.thread.thread_id == thread }) { return (entry, true, false) }
        if let entry = list.running.first(where: { $0.thread.thread_id == thread }) { return (entry, false, true) }
        return list.recent.first { $0.thread.thread_id == thread }.map { ($0, false, false) }
    }

    /// The list also reads the saved copy, which goes with the first sync, not again with every update.
    func testTheSavedCopyIsDroppedOnce() async throws {
        try launch()
        try await waitUntil("live list") { browse.state.hasSynced && browse.state.savedAtMs == nil }
        XCTAssertFalse(try redraws({ _ = browse.cached }) { try publish("manage", ["fixture": true]) })
        XCTAssertNil(browse.cached)
    }

    func testAChecksOperationDoesNotDrawTheChatListAgain() async throws {
        try launch()
        try await waitUntil("live list") { browse.state.hasSynced && browse.state.savedAtMs == nil }
        let list = { _ = deviceSlices(self.browse) }
        XCTAssertFalse(try redraws(list) {
            try publish("operations", OperationsView(items: [CoreOperation(intent_id: "check", state: "succeeded", error: nil)]))
        })
        XCTAssertFalse(try redraws(list) { try publish("manage", ["fixture": false]) })
    }

    func testTheChatListFollowsItsChats() async throws {
        try launch()
        try await waitUntil("live list") { browse.state.hasSynced && browse.state.savedAtMs == nil }
        let list = { _ = deviceSlices(self.browse) }
        var workspaces = try XCTUnwrap(K09.workspacesLive.data)
        let space = try XCTUnwrap(workspaces.items.first), chat = try XCTUnwrap(space.threads.first { listed($0) })
        let index = try XCTUnwrap(space.threads.firstIndex { $0.thread_id == chat.thread_id })
        func attention(needs: Bool = false, running: Bool = false) -> AttentionView {
            let item = AttentionChat(workspace_id: chat.workspace_id, thread_id: chat.thread_id, title: chat.title, deep_link: "",
                                     state: running ? .running : .unread, status: running ? "running" : "completed", last_activity_at_ms: NOW)
            return AttentionView(items: [], count: needs ? 1 : 0, loading: false,
                needs: needs ? [AttentionNeed(workspace_id: chat.workspace_id, thread_id: chat.thread_id, kind: .needs_approval,
                                              title: chat.title, deep_link: "")] : [],
                needs_you: needs ? 1 : 0, running: running ? [item] : [], running_count: running ? 1 : 0,
                recent: needs || running ? [] : [item])
        }

        XCTAssertTrue(try redraws(list) { try publish("attention", attention(running: true)) }, "a chat starts working")
        XCTAssertEqual(row(chat.thread_id)?.running, true)
        // A new message: its time (and here its title) moves on.
        workspaces.items[0].threads[index].title = "The new message's title"
        workspaces.items[0].threads[index].last_activity_at_ms = NOW + 60_000
        XCTAssertTrue(try redraws(list) { try publish("workspaces", workspaces) }, "a new message")
        XCTAssertEqual(row(chat.thread_id)?.entry.thread.title, "The new message's title")
        XCTAssertTrue(try redraws(list) { try publish("attention", attention(needs: true)) }, "an approval")
        XCTAssertEqual(row(chat.thread_id)?.needs, true)
        XCTAssertTrue(try redraws(list) { try publish("attention", attention()) }, "a finished chat")
        XCTAssertEqual(row(chat.thread_id)?.needs, false)
        XCTAssertEqual(row(chat.thread_id)?.running, false)
        // A companion's own chat leaves the list.
        let companion = Data(#"{"api_version":1,"revision":"9","data":{"supported":true,"companions":[{"id":"juniper","name":"Juniper","thread_id":"\#(chat.thread_id)"}]},"error":null}"#.utf8)
        let store = try XCTUnwrap(hosts.session("alpha")).store
        XCTAssertTrue(redraws(list) { store.apply(["companion": companion]) }, "a companion")
        XCTAssertNil(row(chat.thread_id))
        // The computer goes offline.
        XCTAssertEqual(deviceSlices(browse).map { deviceStatus($0.state) }, [.online])
        var view = hostView("alpha", "Studio", phase: "reconnecting", lifecycle: .foreground, sync: "stale")
        view.connection = "offline"
        view.connection_notice = true
        XCTAssertTrue(try redraws(list) { try publish("hosts", HostsView(items: [view], operations: [])) }, "an offline computer")
        XCTAssertEqual(deviceSlices(browse).map { deviceStatus($0.state) }, [.offline])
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
