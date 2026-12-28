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
    var failNextHandle = false
    var enableThread = false
    var failFirstFocus = false
    var catalogReady = true
    var focusCount = 0
    private var focusedKey: (String, String)?
    private var workspaces: [Workspace] = []

    init(_ saved: SavedHost, offline: Bool, revoked: Bool, holdDelete: Bool) {
        self.saved = saved
        self.offline = offline
        self.holdDelete = holdDelete
        row = hostView(saved.id, saved.label, phase: offline ? "failed" : "ready", auth: revoked ? "repair_required" : "paired")
    }

    func setReadyStale() {
        lock.lock(); defer { lock.unlock() }
        row.phase = "ready"
        row.sync_state = "stale"
        row.connection = "ready"
        row.connection_notice = false
        row.error = nil
    }

    func setFailed() {
        lock.lock(); defer { lock.unlock() }
        row.phase = "failed"
        row.connection = "failed"
        row.connection_notice = true
        row.error = LocalError(domain: "auth", code: "cancelled", message: "Connection failed", retryable: false)
    }

    func publishCatalog(ws: String, thread: String, title: String) {
        lock.lock(); defer { lock.unlock() }
        let summary = ThreadSummary(workspace_id: ws, thread_id: thread, title: title, provider: "claude", model: "claude",
                                    cwd: "/sls", open: true, archived: false, last_activity_at_ms: 1_700_000_000_000,
                                    status: "idle", history_bucket: "Today")
        workspaces = [Workspace(workspace_id: ws, label: "mirage", path: "/sls", open: true, panes: [], threads: [summary])]
        catalogReady = true
        row.phase = "ready"
        row.sync_state = "ready"
        row.connection = "ready"
        row.connection_notice = false
        row.error = nil
    }

    func handle(_ bytes: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if failNextHandle {
            failNextHandle = false
            throw CoreBridgeError.status(7)
        }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        var effects: [Effect] = []
        var scopes = ["hosts", "operations", "workspaces"]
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
            else if row.auth_state == "paired" {
                row.phase = "ready"
                row.sync_state = "ready"
                row.connection = "ready"
                row.connection_notice = false
                row.error = nil
            }
        case .focus(let e):
            if enableThread, let ws = e.workspace_id, let th = e.thread_id {
                focusCount += 1
                if failFirstFocus {
                    op = CoreOperation(intent_id: e.intent_id, state: "failed",
                                       error: LocalError(domain: "chat", code: "unavailable", message: "Temporarily unavailable", retryable: true))
                } else {
                    focusedKey = (ws, th)
                    op = CoreOperation(intent_id: e.intent_id, state: "succeeded", error: nil)
                    scopes.append(chatSelector("thread", ws, th))
                    scopes.append(chatSelector("composer", ws, th))
                }
            } else if e.workspace_id == nil && e.thread_id == nil {
                focusedKey = nil
            }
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
            revision: String(sequence), scopes: scopes)))
        return try encoded(EffectBatch(api_version: 1, revision: String(sequence), effects: effects))
    }

    func query(_ selector: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if selector == "operations" {
            return try encoded(OperationsQuery(api_version: 1, revision: String(sequence),
                data: OperationsView(items: op.map { [$0] } ?? []), error: nil))
        }
        if selector == "workspaces" {
            return try encoded(WorkspacesQuery(api_version: 1, revision: String(sequence),
                data: WorkspacesView(items: catalogReady ? workspaces : [], loading: !catalogReady, stale: false, error: nil,
                                     history: HistoryView(query: "", items: [], next_cursor: nil, loading: false, error: nil)),
                error: nil))
        }
        if selector.hasPrefix("thread:"), let (ws, th) = focusedKey {
            let summary = ThreadSummary(workspace_id: ws, thread_id: th, title: "Fall Email Data Pipeline", provider: "claude",
                                        model: "claude", cwd: "/sls", open: true, archived: false, last_activity_at_ms: 1_700_000_000_000,
                                        status: "idle", history_bucket: "Today")
            return try encoded(ThreadQuery(api_version: 1, revision: String(sequence),
                data: ChatThreadView(thread: summary,
                                     rows: [ChatRow(id: "m-1", role: "assistant", author: "Claude", body: "SLS transcript body",
                                                    created_at_ms: 1_700_000_000_000, delivery: "delivered", message_id: "m-1")],
                                     page: ChatPage(has_older: false, cursor: nil, loading: false),
                                     turn: nil, approval: nil, usage: nil, stale: false, error: nil),
                error: nil))
        }
        if selector.hasPrefix("composer:"), focusedKey != nil {
            return try encoded(ComposerQuery(api_version: 1, revision: String(sequence),
                data: ChatComposerView(draft: ChatDraft(revision: "1", text: "", attachments: [], persisted: true),
                                       selection: ChatSelection(provider: "claude", model: "claude", effort: "", access: "", speed: ""),
                                       catalogs: ChatCatalogs(),
                                       mentions: [],
                                       provider_ready: true,
                                       can_send: true,
                                       can_stop: false,
                                       send_operation: nil,
                                       followup: nil,
                                       shell_confirmation: nil,
                                       error: nil),
                error: nil))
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

    func testForgetThisHostRemovesOnlyThisDevicesPairingEvenOffline() async throws {
        try seed()
        offline = true
        let model = try await launch()
        XCTAssertTrue(canForgetHost(try XCTUnwrap(model.row("alpha"))))
        model.forget("alpha")
        // A local wipe (no revoke the unreachable host can't confirm), then the entry leaves the list.
        try await waitUntil("forgotten") { model.rows.map(\.saved.id) == ["beta"] }
        XCTAssertEqual(core("alpha").events.count { if case .forget_host = $0 { return true }; return false }, 1)
        XCTAssertEqual(core("alpha").events.count { if case .sign_out = $0 { return true }; return false }, 0)
        XCTAssertEqual(core("beta").events.count { if case .forget_host = $0 { return true }; return false }, 0)
        XCTAssertEqual(model.active, "beta")
        XCTAssertEqual(try catalog().hosts.map(\.id), ["beta"])
        XCTAssertNil(storage.values["vc/1/alpha/credential"])
        XCTAssertNotNil(storage.values["vc/1/beta/credential"])
    }

    func testForgetIsOfferedForRevokedHostsButNotMidRemovalAndMatchesAndroidWording() {
        let view = hostView("a", "A", phase: "failed", auth: "repair_required")
        XCTAssertTrue(canForgetHost(HostRow(saved: SavedHost(id: "a", label: "A"), view: view)))
        var signedOut = view; signedOut.auth_state = "signed_out"
        XCTAssertTrue(canForgetHost(HostRow(saved: SavedHost(id: "a", label: "A"), view: signedOut)))
        var removing = view; removing.auth_state = "signing_out"
        XCTAssertFalse(canForgetHost(HostRow(saved: SavedHost(id: "a", label: "A"), view: removing)))
        XCTAssertFalse(canForgetHost(HostRow(saved: SavedHost(id: "a", label: "A"), view: view, fatal: true)))
        XCTAssertFalse(canForgetHost(HostRow(saved: SavedHost(id: "a", label: "A"), view: nil)))
        XCTAssertEqual(forgetHostAction, "Forget this host")
        XCTAssertEqual(forgetHostTitle("Alpha"), "Forget Alpha?")
        XCTAssertEqual(forgetHostMessage("iPhone"),
                       "This removes the pairing from this iPhone: its credential, host trust and cached chats. "
                       + "It doesn't sign out on the host, so this iPhone may stay listed there until you revoke it on the desktop. "
                       + "You can pair again any time.")
    }

    /// A row shows the receipt of its own last action. The receipts of other work, which come with
    /// every check, must not draw the lists that show the row.
    func testARowFollowsOnlyItsOwnActionsReceipt() async throws {
        try seed()
        offline = true
        let model = try await launch()
        model.signOut("alpha")
        try await waitUntil("sign-out answered") { model.row("alpha")?.operation?.state == "uncertain" && model.row("alpha")?.busy == false }
        let own = try XCTUnwrap(model.row("alpha")?.operation)
        let store = try XCTUnwrap(model.session("alpha")).store
        func operations(_ items: [CoreOperation]) throws -> [String: Data] {
            ["operations": try encoded(OperationsQuery(api_version: 1, revision: UUID().uuidString, data: OperationsView(items: items), error: nil))]
        }
        let check = CoreOperation(intent_id: "check", state: "succeeded", error: nil)
        XCTAssertFalse(try redraws({ _ = model.rows }, after: { store.apply(try operations([own, check])) }))
        let failed = CoreOperation(intent_id: own.intent_id, state: "failed", error: LocalError(domain: "auth", code: "sign_out_unconfirmed", message: "", retryable: true))
        XCTAssertTrue(try redraws({ _ = model.rows }, after: { store.apply(try operations([check, failed])) }))
        XCTAssertEqual(model.row("alpha")?.operation?.state, "failed")
        XCTAssertTrue(try redraws({ _ = model.rows }, after: { store.apply(try operations([check])) }))
        XCTAssertNil(model.row("alpha")?.operation)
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

    func testFatalSessionReopensOnRetryAndMultiHostForegroundRecoversAllPairedHosts() async throws {
        try seed()
        let model = try await launch()
        let firstAlpha = try XCTUnwrap(model.session("alpha"))
        let alphaCoreCountBefore = cores.filter { $0.saved.id == "alpha" }.count

        // 1) Simulate dead CoreHost on alpha (matches 15:19 Fold fatal host state).
        core("alpha").failNextHandle = true
        _ = try? await coreHosts["alpha"]?.send(.foreground(EventForeground(now_ms: 0, wall_time_ms: 0)))
        try await waitUntil("alpha marked fatal") { model.row("alpha")?.fatal == true }

        // Manual retry reopens a fresh session + CoreHost without relaunch.
        model.retry("alpha")
        try await waitUntil("alpha reopened and ready") {
            self.cores.filter { $0.saved.id == "alpha" }.count > alphaCoreCountBefore
                && model.row("alpha")?.fatal == false
                && model.row("alpha")?.view?.phase == "ready"
        }
        XCTAssertTrue(model.session("alpha") !== firstAlpha)

        // 2) Both alpha (active) and beta (non-active) enter failed state -> foreground resume recovers BOTH hosts.
        core("alpha").setFailed()
        core("beta").setFailed()
        try await coreHosts["alpha"]?.send(.foreground(EventForeground(now_ms: 0, wall_time_ms: 0)))
        try await coreHosts["beta"]?.send(.foreground(EventForeground(now_ms: 0, wall_time_ms: 0)))
        try await waitUntil("both failed") {
            model.row("alpha")?.view?.phase == "failed" && model.row("beta")?.view?.phase == "failed"
        }

        model.foreground(false)
        model.foreground(true)
        try await waitUntil("both hosts recovered on foreground") {
            model.row("alpha")?.view?.phase == "ready" && model.row("beta")?.view?.phase == "ready"
        }
    }

    func testStalledRemoteThreadRecoversTranscriptAndComposerOnCatalogAndReopen() async throws {
        try seed()
        let model = try await launch()
        let browse = BrowseModel(hosts: model)
        let slsBrowse = browse.pinned("beta")
        let slsCore = core("beta")
        slsCore.enableThread = true
        slsCore.failFirstFocus = true
        slsCore.catalogReady = false
        slsCore.setReadyStale()
        try await coreHosts["beta"]?.send(.foreground(EventForeground(now_ms: 0, wall_time_ms: 0)))
        try await waitUntil("beta stale") { model.row("beta")?.view?.sync_state == "stale" }

        let transcript = TranscriptModel(browse: slsBrowse, workspaceID: "ws-mirage", threadID: "th-pipeline")
        transcript.start()
        transcript.setVisible(true)
        defer { transcript.stop() }

        // First focus fails transiently; thread and composer stay unloaded until SLS catalog/sync arrives.
        try await waitUntil("first focus attempted") { slsCore.focusCount >= 1 }
        XCTAssertNil(transcript.thread)
        XCTAssertNil(transcript.composer)

        // Catalog arrives & sync settles -> TranscriptModel automatically re-focuses and loads BOTH transcript AND composer.
        slsCore.failFirstFocus = false
        slsCore.publishCatalog(ws: "ws-mirage", thread: "th-pipeline", title: "Fall Email Data Pipeline")
        model.retry("beta")
        try await waitUntil("transcript and composer hydrated") {
            transcript.thread?.rows.first?.body == "SLS transcript body" && transcript.composer?.can_send == true
        }
        XCTAssertEqual(transcriptPlaceholder(transcript.state), nil)
        XCTAssertNotEqual(composerFieldPlaceholder(view: transcript.composer, state: transcript.state, followup: nil), "Loading…")
    }

    func testWarmReopenPreservesCachedTranscriptImmediatelyWithoutLoadingFlash() async throws {
        try seed()
        let model = try await launch()
        let browse = BrowseModel(hosts: model)
        let slsBrowse = browse.pinned("beta")
        let slsCore = core("beta")
        slsCore.enableThread = true
        slsCore.catalogReady = true
        slsCore.publishCatalog(ws: "ws-mirage", thread: "th-pipeline", title: "Fall Email Data Pipeline")
        try await coreHosts["beta"]?.send(.foreground(EventForeground(now_ms: 0, wall_time_ms: 0)))
        try await waitUntil("beta ready") { model.row("beta")?.view?.sync_state == "ready" }

        let first = TranscriptModel(browse: slsBrowse, workspaceID: "ws-mirage", threadID: "th-pipeline")
        first.start()
        first.setVisible(true)
        try await waitUntil("initial transcript hydrated") {
            first.thread?.rows.first?.body == "SLS transcript body" && first.composer?.can_send == true
        }
        first.setVisible(false)
        first.stop()

        // Warm reopen: init() + start()/bind() must preserve the cached transcript synchronously
        // on Frame 1 with zero "Loading conversation…" flash and bind the warm host immediately.
        let reopened = TranscriptModel(browse: slsBrowse, workspaceID: "ws-mirage", threadID: "th-pipeline")
        defer { reopened.stop() }
        XCTAssertEqual(reopened.thread?.rows.first?.body, "SLS transcript body")
        XCTAssertEqual(transcriptPlaceholder(reopened.state), nil)

        reopened.start()
        reopened.setVisible(true)
        XCTAssertEqual(reopened.thread?.rows.first?.body, "SLS transcript body")
        XCTAssertEqual(reopened.composer?.can_send, true)
        XCTAssertEqual(transcriptPlaceholder(reopened.state), nil)
        XCTAssertNotNil(reopened.host)
    }
}
