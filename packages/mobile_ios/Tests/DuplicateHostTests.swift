import XCTest
@testable import VerdeApp

private let runtimeA = "0123456789abcdef0123456789abcdef"
private let runtimeB = "fedcba9876543210fedcba9876543210"
private let grant = "00112233445566778899aabbccddeeff"
private let code = String(repeating: "ab", count: 32)

private func identityView(_ id: String, runtime: String?, origin: String?, phase: String = "ready",
                          auth: String = "paired", trust: Bool = false) -> HostView {
    var view = hostView(id, id, phase: phase, lifecycle: .foreground, auth: auth, sync: phase == "ready" ? "ready" : "loading")
    view.runtime_id = runtime
    view.https_url = origin
    view.scopes = ["chat:read"]
    if trust { view.trust_proposal = TrustProposal(id: "p", origin: origin ?? "https://x", spki_sha256: String(repeating: "0", count: 64), runtime_id: runtime) }
    return view
}

/// A host whose stored pin names a runtime; live hosts are ready, dead ones failed after the notice.
private final class IdentityCore: HostCore {
    let saved: SavedHost
    let events = EventLog()
    private let lock = NSLock()
    private var row: HostView
    private var op: CoreOperation?
    private var record = "credential"
    private var sequence = 0

    init(_ saved: SavedHost, runtime: String?, origin: String?, live: Bool, auth: String) {
        self.saved = saved
        row = identityView(saved.id, runtime: runtime, origin: origin, phase: live ? "ready" : "failed", auth: auth)
        row.lifecycle = .background
        row.connection = live ? "ready" : "reconnecting"
        row.connection_notice = !live
    }

    func handle(_ bytes: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        var effects: [Effect] = []
        func next() -> String { sequence += 1; return "e\(sequence)" }
        func delete() {
            effects.append(.secure_store_delete(EffectSecureStoreDelete(effect_id: next(), generation: "1", key: "vc/1/\(saved.id)/\(record)")))
        }
        switch event {
        case .foreground: row.lifecycle = .foreground
        case .background: row.lifecycle = .background
        case .forget_host(let e):
            XCTAssertEqual(e.host_id, saved.id)
            op = CoreOperation(intent_id: e.intent_id, state: "pending", error: nil)
            row.auth_state = "signing_out"
            delete()
        case .secure_store_done:
            if record == "credential" { record = "profile"; delete() }
            else { row.auth_state = "signed_out"; op?.state = "succeeded" }
        default: break
        }
        events.append(event)
        effects.append(.state_changed(EffectStateChanged(effect_id: next(), generation: "1", revision: String(sequence), scopes: ["hosts", "operations"])))
        return try encoded(EffectBatch(api_version: 1, revision: String(sequence), effects: effects))
    }

    func query(_ selector: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if selector == "operations" {
            return try encoded(OperationsQuery(api_version: 1, revision: String(sequence), data: OperationsView(items: op.map { [$0] } ?? []), error: nil))
        }
        return try encoded(HostsQuery(api_version: 1, revision: String(sequence),
                                      data: HostsView(items: [row], operations: op.map { [$0] } ?? []), error: nil))
    }

    func close() {}
}

/// Re-pairing a host used to leave a dead "My host" next to a live "My host": two identical labels,
/// a red offline line for the dead one over a working list, and questions that seemed to depend on
/// which duplicate was picked. Twin of the Android `DuplicateHostTest`.
@MainActor
final class DuplicateHostTests: XCTestCase {
    private struct Spec { let runtime: String?; let origin: String?; let live: Bool; var auth = "paired" }

    private let storage = MemoryStorage()
    private var specs: [String: Spec] = [:]
    private var cores: [String: IdentityCore] = [:]
    private var models: [HostsModel] = []

    override func tearDown() async throws {
        for model in models { await model.close() }
        models = []
        cores = [:]
        QuestionLog.reset()
    }

    private func seed(_ hosts: [SavedHost], active: String) throws {
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: hosts, active: active)))
        for host in hosts { for record in ["credential", "profile"] { storage.set("vc/1/\(host.id)/\(record)", Data("fixture".utf8)) } }
    }

    private func launch() async throws -> HostsModel {
        let storage = self.storage
        let model = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { [unowned self] saved, store in
            let spec = self.specs[saved.id] ?? Spec(runtime: nil, origin: nil, live: true)
            let fake = IdentityCore(saved, runtime: spec.runtime, origin: spec.origin, live: spec.live, auth: spec.auth)
            self.cores[saved.id] = fake
            return CoreHost(core: fake, store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        models.append(model)
        model.foreground(true)
        model.network(NetworkState(available: true, id: "net-1"))
        model.begin()
        try await waitUntil("hosts ready") { !model.loading && model.rows.allSatisfy { $0.view?.lifecycle == .foreground } }
        return model
    }

    private func catalog() throws -> HostCatalog {
        try JSONDecoder().decode(HostCatalog.self, from: XCTUnwrap(storage.values[HostsModel.catalogKey]))
    }

    private func forgets(_ id: String) -> Int {
        cores[id]?.events.count { if case .forget_host = $0 { return true }; return false } ?? 0
    }

    // MARK: Labels

    func testPairLinksNameTheMachineAndNeverRepeatALabel() {
        let link = "verde://pair?host=https%3A%2F%2Frichetech.tail1234.ts.net%3A8443&grant_id=\(grant)#code=\(code)"
        XCTAssertEqual(pairLinkOrigin(link), "https://richetech.tail1234.ts.net:8443")
        XCTAssertEqual(pairLinkOrigin("https://verdeai.dev/pair?grant_id=\(grant)&host=https%3A%2F%2F10.0.0.5%3A8443#code=\(code)"), "https://10.0.0.5:8443")
        XCTAssertNil(pairLinkOrigin("https://example.com/pair?host=x#code=\(code)"))
        XCTAssertNil(pairLinkOrigin("verde://pair?grant_id=\(grant)#code=\(code)"))
        XCTAssertEqual(machineLabel(fromOrigin: "https://richetech.tail1234.ts.net:8443"), "richetech")
        XCTAssertEqual(machineLabel(fromOrigin: "https://10.0.0.5:8443"), "10.0.0.5")
        XCTAssertNil(machineLabel(fromOrigin: nil))
        XCTAssertEqual(defaultPairLabel(link: link, taken: ["My host"]), "richetech")
        XCTAssertEqual(defaultPairLabel(link: link, taken: ["My host", "Richetech"]), "richetech 2")
        XCTAssertEqual(defaultPairLabel(link: "not a link", taken: ["My host"]), "My host 2")
        XCTAssertEqual(uniqueHostLabel("My host", taken: ["My host", "my host 2"]), "My host 3")
    }

    func testLoadedCatalogsWithTwinLabelsGetSuffixes() {
        let hosts = [SavedHost(id: "a", label: "My host"), SavedHost(id: "b", label: "My host"), SavedHost(id: "c", label: "Work"),
                     SavedHost(id: "d", label: "my host")]
        XCTAssertEqual(disambiguateHostLabels(hosts).map(\.label), ["My host", "My host 2", "Work", "my host 3"])
        let distinct = [SavedHost(id: "a", label: "A"), SavedHost(id: "b", label: "B")]
        XCTAssertEqual(disambiguateHostLabels(distinct), distinct)
    }

    func testAMergeKeepsTheUsersNameAndDropsTieBreakSuffixes() {
        let origin = "https://richetech.tail1.ts.net"
        XCTAssertEqual(mergedHostLabel(keeper: "My host 2", keeperOrigin: origin, stale: "My host", staleOrigin: nil), "My host")
        XCTAssertEqual(mergedHostLabel(keeper: "richetech", keeperOrigin: origin, stale: "Work Mac", staleOrigin: origin), "Work Mac")
        XCTAssertEqual(mergedHostLabel(keeper: "richetech", keeperOrigin: origin, stale: "My host", staleOrigin: origin), "richetech")
        XCTAssertEqual(mergedHostLabel(keeper: "Studio", keeperOrigin: origin, stale: "Work Mac", staleOrigin: origin), "Studio")
    }

    // MARK: Same-runtime detection

    private func row(_ id: String, _ runtime: String?, origin: String? = nil, phase: String = "ready", auth: String = "paired",
                     fatal: Bool = false, trust: Bool = false) -> HostRow {
        HostRow(saved: SavedHost(id: id, label: id), view: identityView(id, runtime: runtime, origin: origin, phase: phase, auth: auth, trust: trust),
                fatal: fatal)
    }

    func testOnlyStaleEntriesForTheSameRuntimeAreRetired() {
        let expected = [StaleHost(staleID: "old", keeperID: "new")]
        XCTAssertEqual(staleDuplicateHosts([row("old", runtimeA, phase: "failed"), row("new", runtimeA)], active: "new", pairing: nil), expected)
        XCTAssertEqual(staleDuplicateHosts([row("old", runtimeA, phase: "failed"), row("new", runtimeA)], active: "old", pairing: nil), expected)
        XCTAssertEqual(staleDuplicateHosts([row("old", runtimeA, phase: "failed", auth: "repair_required"), row("new", runtimeA)],
                                           active: "new", pairing: nil), expected)
        // A reinstalled host keeps its origin but gets a new runtime id.
        XCTAssertEqual(staleDuplicateHosts([row("old", runtimeA, origin: "https://h.ts.net/", phase: "failed"),
                                            row("new", runtimeB, origin: "https://H.ts.net")], active: "new", pairing: nil), expected)
        // Two live entries merge only on the same runtime id; the active one is kept.
        XCTAssertEqual(staleDuplicateHosts([row("a", runtimeA), row("b", runtimeA)], active: "a", pairing: nil),
                       [StaleHost(staleID: "b", keeperID: "a")])
        XCTAssertEqual(staleDuplicateHosts([row("a", runtimeA, origin: "https://h"), row("b", runtimeB, origin: "https://h")], active: "a", pairing: nil), [])
        // Different machines, nothing live, mid-pairing, mid-removal, fatal or trust review: untouched.
        XCTAssertEqual(staleDuplicateHosts([row("a", runtimeA), row("b", runtimeB, phase: "failed")], active: "a", pairing: nil), [])
        XCTAssertEqual(staleDuplicateHosts([row("a", runtimeA, phase: "failed"), row("b", runtimeA, phase: "failed")], active: "a", pairing: nil), [])
        XCTAssertEqual(staleDuplicateHosts([row("a", runtimeA), row("b", runtimeA, phase: "failed")], active: "a", pairing: "b"), [])
        XCTAssertEqual(staleDuplicateHosts([row("a", runtimeA), row("b", runtimeA, phase: "failed", auth: "signing_out")], active: "a", pairing: nil), [])
        XCTAssertEqual(staleDuplicateHosts([row("a", runtimeA), row("b", runtimeA, phase: "failed", fatal: true)], active: "a", pairing: nil), [])
        XCTAssertEqual(staleDuplicateHosts([row("a", runtimeA), row("b", runtimeA, phase: "failed", trust: true)], active: "a", pairing: nil), [])
    }

    // MARK: Through HostsModel

    func testADeadRePairDuplicateIsForgottenAndFoldedIntoTheLiveHost() async throws {
        try seed([SavedHost(id: "old", label: "My host"), SavedHost(id: "new", label: "My host")], active: "new")
        specs["old"] = Spec(runtime: runtimeA, origin: "https://richetech.ts.net:8443", live: false)
        specs["new"] = Spec(runtime: runtimeA, origin: "https://richetech.ts.net:8443", live: true)
        let model = try await launch()
        try await waitUntil("merged") { model.rows.map(\.saved.id) == ["new"] }
        XCTAssertEqual(forgets("old"), 1)
        XCTAssertEqual(forgets("new"), 0)
        // The tie-break suffix added at load goes away once the twin is gone.
        XCTAssertEqual(model.rows.first?.saved.label, "My host")
        XCTAssertEqual(model.active, "new")
        XCTAssertEqual(try catalog(), HostCatalog(hosts: [SavedHost(id: "new", label: "My host")], active: "new"))
        XCTAssertNil(storage.values["vc/1/old/credential"])
        XCTAssertNotNil(storage.values["vc/1/new/credential"])
    }

    func testAnActiveDeadDuplicateHandsSelectionToTheLiveHost() async throws {
        try seed([SavedHost(id: "new", label: "richetech"), SavedHost(id: "old", label: "Work Mac")], active: "old")
        specs["old"] = Spec(runtime: runtimeA, origin: "https://richetech.ts.net", live: false, auth: "repair_required")
        specs["new"] = Spec(runtime: runtimeA, origin: "https://richetech.ts.net", live: true)
        let model = try await launch()
        try await waitUntil("merged") { model.rows.map(\.saved.id) == ["new"] }
        XCTAssertEqual(model.active, "new")
        // The user's own name for the machine survives the merge.
        XCTAssertEqual(try catalog().hosts.map(\.label), ["Work Mac"])
    }

    func testTwoMachinesKeepBothEntriesWithDistinctLabels() async throws {
        try seed([SavedHost(id: "a", label: "My host"), SavedHost(id: "b", label: "My host")], active: "a")
        specs["a"] = Spec(runtime: runtimeA, origin: "https://a.ts.net", live: true)
        specs["b"] = Spec(runtime: runtimeB, origin: "https://b.ts.net", live: false)
        let model = try await launch()
        XCTAssertEqual(model.rows.map(\.saved.label), ["My host", "My host 2"])
        XCTAssertEqual(try catalog().hosts.map(\.label), ["My host", "My host 2"])
        XCTAssertEqual(forgets("a") + forgets("b"), 0)
    }

    func testAPairLinkAddsTheMachineByNameAndRenamingOntoAnotherNameIsRefused() async throws {
        try seed([SavedHost(id: "a", label: "richetech")], active: "a")
        specs["a"] = Spec(runtime: runtimeA, origin: "https://richetech.ts.net", live: true)
        let model = try await launch()
        model.receiveLink("verde://pair?host=https%3A%2F%2Frichetech.ts.net&grant_id=\(grant)#code=\(code)")
        XCTAssertEqual(model.rows.map(\.saved.label), ["richetech", "richetech 2"])
        let added = try XCTUnwrap(model.rows.last?.saved.id)
        XCTAssertFalse(model.rename(added, label: "RICHETECH"))
        XCTAssertNotNil(model.error)
        XCTAssertEqual(try catalog().hosts.map(\.label), ["richetech", "richetech 2"])
    }

    func testTheFirstLaunchSlotIsNamedAfterTheMachineItPairsWith() async throws {
        specs["primary"] = Spec(runtime: nil, origin: nil, live: false, auth: "unpaired")
        let model = try await launch()
        XCTAssertEqual(model.rows.map(\.saved.label), ["My host"])
        model.receiveLink("verde://pair?host=https%3A%2F%2Fstudio.tail1.ts.net&grant_id=\(grant)#code=\(code)")
        XCTAssertEqual(model.rows.map(\.saved.label), ["studio"])
        XCTAssertEqual(try catalog().hosts.map(\.label), ["studio"])
    }

    // MARK: The offline line belongs to the selected device

    private func slice(_ id: String, phase: String = "ready", connection: String = "ready", notice: Bool = false,
                       auth: String = "paired") -> DeviceSlice {
        var view = identityView(id, runtime: nil, origin: nil, phase: phase, auth: auth)
        view.connection = connection
        view.connection_notice = notice
        var state = BrowseState(hostID: id, row: HostRow(saved: SavedHost(id: id, label: id), view: view))
        state.workspaces = WorkspacesView(items: [], loading: false, stale: false, error: nil,
                                          history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil))
        state.hasSynced = true
        return DeviceSlice(id: id, label: id, index: 0, state: state)
    }

    func testAnotherDevicesOutageIsAQuietBadgeNotARedLine() {
        let dead = slice("old", phase: "failed", connection: "reconnecting", notice: true)
        let live = slice("new")
        XCTAssertEqual(deviceStatus(dead.state), .offline)
        XCTAssertFalse(isProminentDevice("old", active: "new", filter: ChatListFilter(), visibleCount: 2))
        XCTAssertFalse(showsDeviceLine(.offline, prominent: false))
        XCTAssertFalse(showsDeviceLine(.reconnecting, prominent: false))
        XCTAssertEqual(quietOfflineDevices([dead, live], active: "new", filter: ChatListFilter()).map(\.id), ["old"])
        XCTAssertEqual(deviceMenuAccessibility(nil, quietOffline: 1), "Devices: All devices · 1 offline")
        // Selected, filtered to, or alone, it is the device the list is about and keeps its red line.
        XCTAssertTrue(showsDeviceLine(.offline, prominent: isProminentDevice("old", active: "old", filter: ChatListFilter(), visibleCount: 2)))
        XCTAssertTrue(isProminentDevice("old", active: "new", filter: ChatListFilter(device: "old"), visibleCount: 1))
        XCTAssertTrue(isProminentDevice("old", active: "new", filter: ChatListFilter(workspace: WorkspaceRef(host: "old", workspace: "w")), visibleCount: 2))
        XCTAssertEqual(quietOfflineDevices([dead, live], active: "old", filter: ChatListFilter()).map(\.id), [])
        // Loading and needs-attention lines stay for every device; online never has one.
        XCTAssertTrue(showsDeviceLine(.loading, prominent: false))
        XCTAssertTrue(showsDeviceLine(.needsAttention("pair again"), prominent: false))
        XCTAssertFalse(showsDeviceLine(.online, prominent: true))
    }

    // MARK: Questions come from every connected host, whichever is selected

    private func card(_ id: String, thread: String = "t") -> UserQuestionCard {
        UserQuestionCard(id: id, thread_id: thread, workspace_id: "ws", turn_id: "turn", title: "Pick one", status: "open", questions: [], answers: nil)
    }

    func testNeedsYouCollectsQuestionsFromEveryConnectedHost() {
        var dead = slice("old", phase: "failed", connection: "reconnecting", notice: true)
        var live = slice("new")
        var other = slice("other")
        dead.questions = deliveredQuestions([card("stale")], state: dead.state)
        live.questions = deliveredQuestions([card("q1"), card("q1")], state: live.state)
        other.questions = deliveredQuestions([card("q2", thread: "t2")], state: other.state)
        XCTAssertEqual(dead.questions, [])
        XCTAssertEqual(live.questions.map(\.id), ["q1"])
        // The selected entry being the dead twin changes nothing: each host's own feed reaches Needs you.
        let merged = mergeChatList([dead, live, other], filter: ChatListFilter(), recentLimit: 10)
        XCTAssertEqual(Set(merged.needs.flatMap { entry in entry.questions.map { entry.host + ":" + $0.id } }), ["new:q1", "other:q2"])
        XCTAssertEqual(deliveredQuestions([card("r")], state: slice("revoked", auth: "repair_required").state), [])
    }

    func testQuestionListFailuresAreLoggedWithoutDetailAndThrottled() {
        var lines: [String] = []
        let previous = QuestionLog.sink
        QuestionLog.reset()
        QuestionLog.sink = { lines.append($0) }
        defer { QuestionLog.sink = previous }
        let start = Date(timeIntervalSince1970: 1_000)
        QuestionLog.failure("question_list", QuestionReadError.timeout, now: start)
        QuestionLog.failure("question_list", QuestionReadError.timeout, now: start.addingTimeInterval(1))
        QuestionLog.failure("question_list", QuestionReadError.operation(state: "failed", code: "scope_denied"), now: start.addingTimeInterval(2))
        QuestionLog.failure("question_list", CoreBridgeError.closed, now: start.addingTimeInterval(3))
        QuestionLog.failure("question_list", CancellationError(), now: start.addingTimeInterval(4))
        QuestionLog.failure("question_list", QuestionReadError.timeout, now: start.addingTimeInterval(70))
        XCTAssertEqual(lines, ["question_list failed kind=timeout", "question_list failed kind=operation_failed:scope_denied",
                               "question_list failed kind=timeout"])
    }
}
