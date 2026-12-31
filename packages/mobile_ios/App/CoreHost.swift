import Foundation
import Observation
import Security
import VerdeClient

// Only CoreHost calls this synchronous boundary; no native call spans an await.
protocol HostCore: AnyObject {
    func handle(_ event: Data) throws -> Data
    func query(_ selector: String) throws -> Data
    func close()
    /// True when stateless rendering utilities (`markdown`, `highlight`, `diff`, `diff_index`)
    /// can bypass the serialized actor and call `vc_render_query` directly on any thread.
    var supportsDirectRenderQuery: Bool { get }
}

extension HostCore {
    var supportsDirectRenderQuery: Bool { false }
}

private struct RejectedEvent: Error { let status: Int32 }

/// `rejected` is a transactional core refusal (no state change, host still usable);
/// every other error means the host was closed.
enum CoreBridgeError: Error { case status(Int32), rejected(Int32), closed, invalidOutput }

final class NativeHostCore: HostCore {
    private var handle: OpaquePointer?

    init(config: Config) throws {
        let bytes = try JSONEncoder().encode(config)
        let status = bytes.withUnsafeBytes {
            vc_host_new($0.bindMemory(to: UInt8.self).baseAddress, bytes.count, &handle)
        }
        guard status == 0 else { throw CoreBridgeError.status(status) }
    }

    var supportsDirectRenderQuery: Bool { true }

    func handle(_ event: Data) throws -> Data { try call(event, query: false) }
    func query(_ selector: String) throws -> Data { try call(Data(selector.utf8), query: true) }

    /// Stateless K-11 rendering utility query (`vc_render_query`): thread-safe and off-actor.
    static func renderQuery(_ selector: String) throws -> Data {
        let input = Data(selector.utf8)
        var output = vc_buf(ptr: nil, len: 0)
        defer { vc_buf_free(output) }
        let status = input.withUnsafeBytes { bytes in
            let pointer = bytes.bindMemory(to: UInt8.self).baseAddress
            return vc_render_query(pointer, input.count, &output)
        }
        guard status == 0 else { throw CoreBridgeError.status(status) }
        guard let pointer = output.ptr else { throw CoreBridgeError.invalidOutput }
        return Data(bytes: pointer, count: output.len)
    }
    private func call(_ input: Data, query: Bool) throws -> Data {
        guard let handle else { throw CoreBridgeError.closed }
        var output = vc_buf(ptr: nil, len: 0)
        defer { vc_buf_free(output) }
        let began = ProcessInfo.processInfo.systemUptime
        let status = input.withUnsafeBytes { bytes in
            let pointer = bytes.bindMemory(to: UInt8.self).baseAddress
            return query ? vc_host_query(handle, pointer, input.count, &output)
                : vc_host_handle(handle, pointer, input.count, &output)
        }
        if !query { CoreDiagnostics.event(bytes: input.count, nativeMilliseconds: (ProcessInfo.processInfo.systemUptime - began) * 1000, status: status) }
        guard status == 0 else { throw CoreBridgeError.status(status) }
        guard let pointer = output.ptr else { throw CoreBridgeError.invalidOutput }
        return Data(bytes: pointer, count: output.len)
    }
    func close() {
        if let handle { vc_host_free(handle); self.handle = nil }
    }
    deinit { close() }
}

/// The core's answers by selector. A reader depends on the selectors it reads only: every check
/// publishes its operation, and that must not draw the chat lists again.
@MainActor
final class CoreSnapshots {
    @MainActor @Observable
    fileprivate final class Slot { var data: Data? }
    private var slots: [String: Slot] = [:]

    fileprivate(set) subscript(selector: String) -> Data? {
        get { slot(selector).data }
        set { slot(selector).data = newValue }
    }

    /// Also made for a selector that has no answer yet, so its reader hears of the first one.
    private func slot(_ selector: String) -> Slot {
        if let slot = slots[selector] { return slot }
        let slot = Slot()
        slots[selector] = slot
        return slot
    }

    fileprivate func clear(except kept: Set<String>) {
        for (selector, slot) in slots where slot.data != nil && !kept.contains(selector) { slot.data = nil }
    }
}

@MainActor @Observable
final class CoreViewStore {
    private(set) var hosts: HostsQuery?
    /// Intent outcomes; announced only when a receipt is added, settled or evicted.
    private(set) var operations: OperationsQuery?
    private(set) var home: HomeQuery?
    private(set) var workspaces: WorkspacesQuery?
    /// The core's one "needs you" set and unread count (C8), announced with Home.
    private(set) var attention: AttentionQuery?
    /// This host's file downloads. Progress arrives several times a second, so it is published apart
    /// from everything else (`apply`).
    private(set) var downloads: DownloadsView?
    // Native envelopes; thread envelopes may contain only live rows. Read threadViews for the
    // complete typed transcript, reconstructed without re-encoding saved rows.
    let snapshots = CoreSnapshots()
    private(set) var threadViews: [String: ThreadSnapshot] = [:]
    private(set) var failed = false
    /// Set once this handle's core has reported a completed sync; its projections
    /// are then at least as new as any warm-start cache.
    private(set) var synced = false
    /// Platform observers (host catalog, warm-start cache) run after each publication.
    @ObservationIgnored var onApply: (() -> Void)?
    /// Only `downloads` changed.
    @ObservationIgnored var onDownloads: (() -> Void)?
    @ObservationIgnored private var applySeq: UInt64 = 0
    @ObservationIgnored private var applyWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var currentApplySeq: UInt64 { applySeq }

    func waitForNextApply(after seq: UInt64) async {
        guard applySeq == seq else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if applySeq != seq {
                    continuation.resume()
                } else {
                    applyWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.applyWaiters.removeValue(forKey: id)?.resume()
            }
        }
    }

    private func wakeApplyWaiters() {
        applySeq &+= 1
        let waiters = applyWaiters.values
        applyWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// The chat lists can be hundreds of rows, and every envelope carries a new revision.
    private static let lists: Set<String> = ["home", "workspaces", "attention", "manage"]
    /// Whether two envelopes differ in their revision only.
    static func sameData(_ old: Data, _ new: Data) -> Bool {
        let marker = Data(#","data":"#.utf8)
        guard let a = old.range(of: marker), let b = new.range(of: marker) else { return false }
        return old[a.lowerBound...] == new[b.lowerBound...]
    }

    func apply(_ published: [String: Data], threads: [String: ThreadSnapshot] = [:]) {
        var updates = published
        if let data = updates.removeValue(forKey: "downloads") {
            if let query = try? JSONDecoder().decode(DownloadsQuery.self, from: data) { downloads = query.data } else { failed = true }
            onDownloads?()
            // Never wakes chat lists, caches or push registration for a byte count.
            if updates.isEmpty { return }
        }
        do {
            for (selector, data) in updates {
                // Unchanged rows are not decoded, drawn or cached again.
                if Self.lists.contains(selector), let old = snapshots[selector], Self.sameData(old, data) { continue }
                switch selector {
                case "hosts": hosts = try JSONDecoder().decode(HostsQuery.self, from: data)
                case "operations": operations = try JSONDecoder().decode(OperationsQuery.self, from: data)
                case "home": home = try JSONDecoder().decode(HomeQuery.self, from: data)
                case "workspaces": workspaces = try JSONDecoder().decode(WorkspacesQuery.self, from: data)
                case "attention": attention = try JSONDecoder().decode(AttentionQuery.self, from: data)
                default: break
                }
                snapshots[selector] = data
                if selector.hasPrefix("thread:") { threadViews[selector] = threads[selector] }
            }
            if let row = hosts?.data?.items.first {
                if ["signing_out", "signed_out"].contains(row.auth_state) {
                    // A core-driven wipe also retires every projection held by the platform.
                    home = nil
                    workspaces = nil
                    attention = nil
                    downloads = nil
                    synced = false
                    threadViews.removeAll()
                    snapshots.clear(except: ["hosts", "operations"])
                } else if row.sync_state == "ready", !synced { synced = true } // Writing it again would draw the lists again.
            }
        } catch { failed = true }
        onApply?()
        wakeApplyWaiters()
    }
    func markFailed() { failed = true; onApply?(); wakeApplyWaiters() }
}

/// A batch's effects, tolerating tags newer than this build's generated models: those are
/// dropped (their fields are never read or logged) instead of failing the host. A known
/// effect that fails to decode is still fatal.
struct EffectList: Decodable {
    var effects: [Effect]
    private enum Keys: String, CodingKey { case effects }
    private struct Item: Decodable {
        let effect: Effect?
        init(from decoder: Decoder) throws {
            do { effect = try Effect(from: decoder) }
            catch DecodingError.dataCorrupted(let context) where context.codingPath.last?.stringValue == "type" { effect = nil }
        }
    }
    init(from decoder: Decoder) throws {
        effects = try decoder.container(keyedBy: Keys.self).decode([Item].self, forKey: .effects).compactMap(\.effect)
    }
}

protocol CoreTransport: AnyObject {
    func execute(_ effect: Effect, emit: @escaping (Event) -> Void)
    func stop()
    func takeFile(_ id: String) -> FileBytes?
    func discardFile(_ id: String)
    /// The core is about to shut down: its last effects must not end what iOS transfers by itself.
    func willShutdown()
}
extension CoreTransport {
    func willShutdown() {}
    func takeFile(_ id: String) -> FileBytes? { nil }
    func discardFile(_ id: String) {}
}

actor CoreHost {
    private let core: HostCore
    nonisolated let supportsDirectRenderQuery: Bool
    private let transport: CoreTransport
    private let storage: SecureStorage
    private let store: CoreViewStore
    private let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private var pump: Task<Void, Never>?
    private var timers: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var publication: Task<Void, Never>?
    private var lastNowMs: Int64 = 0
    private let uptimeMs: () -> Int64
    private var stopped = false
    private let terminalBridge: TerminalBridge
    // Output for an unregistered terminal reports `unavailable`.
    private var terminals: [String: TerminalVT] = [:]
    /// Latest `terminal:<id>` query results, used to find a newly created session.
    private var terminalViews: [String: Data] = [:]
    private var threadCache = ThreadViewCache()
    /// The `skill_open` read now holding the core's one opened skill (`readSkillUse`).
    var skillRead: String?

    init(core: HostCore, store: CoreViewStore,
         transport: CoreTransport = SessionTransport(), storage: SecureStorage = KeychainStorage(),
         terminals: TerminalBridge = NativeTerminalBridge.shared,
         uptimeMs: @escaping () -> Int64 = { Int64(ProcessInfo.processInfo.systemUptime * 1000) }) {
        self.core = core
        self.supportsDirectRenderQuery = core.supportsDirectRenderQuery
        self.store = store
        self.transport = transport
        self.storage = storage
        self.uptimeMs = uptimeMs
        terminalBridge = terminals
        let channel = AsyncStream<Event>.makeStream()
        events = channel.stream
        continuation = channel.continuation
    }

    private func monotonicNowMs() -> Int64 {
        let raw = uptimeMs()
        if raw > lastNowMs { lastNowMs = raw }
        return lastNowMs
    }

    static func live(hostID: String, label: String, httpsURL: String?, wssURL: String?,
                     store: CoreViewStore, downloads: Downloads? = nil) throws -> CoreHost {
        var entropy = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, entropy.count, &entropy) == errSecSuccess else {
            throw CoreBridgeError.invalidOutput
        }
        let nonce = entropy.prefix(16).map { String(format: "%02x", $0) }.joined()
        let seed = entropy.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let config = Config(api_version: 1, host_id: hostID, label: label, https_url: httpsURL,
                            wss_url: wssURL, client_revision: 1, session_nonce: nonce, jitter_seed: seed)
        return CoreHost(core: try NativeHostCore(config: config), store: store,
                        transport: SessionTransport(downloads: downloads?.executor(hostID)),
                        storage: HostScopedStorage(base: KeychainStorage(), hostID: hostID))
    }

    /// The actor stamps time at delivery, including user intents and async completions.
    func send(_ event: Event) throws {
        try send(event, allowRejected: false)
    }

    private func send(_ event: Event, allowRejected: Bool) throws {
        var shutdown = false
        if case .shutdown = event { shutdown = true }
        try deliver(recoverable: allowRejected || Self.recoverable(event), shutdown: shutdown) {
            let encoded = try JSONEncoder().encode(event)
            guard case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: encoded) else {
                throw CoreBridgeError.invalidOutput
            }
            return object
        }
    }

    /// A user intent this build's generated models don't describe yet: `type` plus its fields
    /// (e.g. live voice). Like every user intent, a core rejection is recoverable, which includes
    /// an older core that doesn't know `type`.
    func sendIntent(_ type: String, _ fields: [String: JSONValue]) throws {
        try deliver(recoverable: true, shutdown: false) {
            var object = fields
            object["type"] = .string(type)
            if object["api_version"] == nil { object["api_version"] = .integer(1) }
            return object
        }
    }

    private func deliver(recoverable: Bool, shutdown: Bool, _ build: () throws -> [String: JSONValue]) throws {
        guard !stopped else { throw CoreBridgeError.closed }
        if pump == nil {
            let events = self.events
            pump = Task { [weak self] in
                for await event in events { await self?.receive(event) }
            }
        }
        if shutdown { transport.willShutdown() }
        do {
            var object = try build()
            object["now_ms"] = .integer(monotonicNowMs())
            object["wall_time_ms"] = .integer(Int64(Date().timeIntervalSince1970 * 1000))
            let output: Data
            do { output = try core.handle(JSONEncoder().encode(JSONValue.object(object))) }
            catch CoreBridgeError.status(let status) where recoverable && (status == 1 || status == 4 || status == 5) {
                // Transactional input/lifecycle/resource rejection returns no
                // effects and leaves the handle usable (e.g. a malformed link).
                throw RejectedEvent(status: status)
            }
            let batch = try JSONDecoder().decode(EffectList.self, from: output)
            try dispatch(batch.effects)
            if shutdown { finish() }
        } catch let rejected as RejectedEvent {
            throw CoreBridgeError.rejected(rejected.status)
        } catch {
            CoreDiagnostics.failure(error)
            // A lost/undecodable batch is fatal; never replay partially dispatched work.
            finish()
            let previous = publication
            publication = Task { await previous?.value; await store.markFailed() }
            throw error
        }
    }

    /// User intents and lifecycle signals. Platform completions stay fatal when
    /// rejected: dropping one would lose an effect the core is waiting for.
    private static func recoverable(_ event: Event) -> Bool {
        switch event {
        case .pair, .trust_decision, .retry_connection, .sign_out, .forget_host,
             .foreground, .background, .network_changed, .focus,
             // Chat intents (I-05): e.g. an overlapping page or an already-answered approval.
             .thread_load_older, .turn_cancel, .turn_ask_again, .approval_decide, .approval_text, .question_list, .question_answer,
             .draft_attachment_chunk, .draft_set, .composer_select, .composer_reply, .send, .slash_search, .slash_run, .mention_search,
             .shell_confirm, .followup_submit, .followup_retry, .followup_send_again, .followup_dismiss, .followup_pull_back, .followup_cancel,
             .new_chat_select, .thread_create, .thread_rename, .thread_close, .thread_sync,
             .links_open, .workspace_create, .workspace_rename, .workspace_identity, .workspace_archive, .workspace_close,
             .directory_list, .history_search, .history_load_more, .file_open,
             .signin_refresh, .signin_decide, .signin_revoke,
             // Downloads: e.g. an unsafe path or an ID the core no longer has.
             .download_start, .download_retry, .download_cancel, .download_dismiss,
             // Workspace explorer: e.g. an old host or an invalid path.
             .workspace_files_list, .workspace_file_read, .workspace_preview_close,
             .workspace_changes_open, .workspace_changes_close, .workspace_file_patch,
             // Terminal intents: e.g. an unencodable key or the 32-record limit.
             // A rejected device reply is dropped, never replayed.
             .terminal_create, .terminal_attach, .terminal_detach, .terminal_kill,
             .terminal_resize, .terminal_input, .terminal_reply,
             // Push (I-10): e.g. registration while offline, or a forwarded push before start.
             .push_register, .push_received,
             // Companions and crew: e.g. a duplicate name or an out-of-budget refresh.
             .companion_refresh, .companion_create, .companion_update, .companion_delete, .companion_set_active,
             .companion_new_conversation, .companion_crew_refresh,
             // Keeping the companion's chat live beside the focused one: a rejection only means no extra tail.
             .chat_watch,
             // Reactions: e.g. `invalid_reaction`; the core rolls its optimistic update back.
             .chat_react,
             // Scheduled tasks: e.g. a malformed target or repeat.
             .schedule_refresh, .schedule_create, .schedule_update, .schedule_delete, .schedule_run,
             // Machines & Usage: e.g. offline host or unsupported capability.
             .insights_refresh: return true
        default: return false
        }
    }

    /// Pure K-11 utility queries (markdown, highlight, diff, diff_index); no state change.
    func query(_ selector: String) throws -> Data {
        guard !stopped else { throw CoreBridgeError.closed }
        return try core.query(selector)
    }

    /// Sends an intent whose receipt is final in the same turn (downloads); returns why it was refused.
    func perform(_ event: Event, intent: String) throws -> LocalError? {
        try send(event)
        let operations = try JSONDecoder().decode(OperationsQuery.self, from: core.query("operations"))
        return operations.data?.items.first { $0.intent_id == intent && $0.state == "failed" }?.error
    }

    func takeFile(_ id: String) -> FileBytes? { transport.takeFile(id) }
    func discardFile(_ id: String) { transport.discardFile(id) }

    // MARK: Terminals (K-12)

    enum TerminalCreation {
        case created(String, TerminalVT)
        /// The core's operation error code for the intent, if it recorded one.
        case failed(String?)
    }

    /// Registers a VT for `id`'s `terminal_output` (one serialized executor per handle).
    /// Device replies go back through `terminal_reply` unless `replies` is false.
    func openTerminal(_ id: String, replies: Bool) throws -> TerminalVT {
        guard !stopped else { throw CoreBridgeError.closed }
        return register(id, replies: replies)
    }

    private func register(_ id: String, replies: Bool) -> TerminalVT {
        let continuation = self.continuation
        let vt = TerminalVT(bridge: terminalBridge) { bytes in
            guard replies else { return }
            continuation.yield(.terminal_reply(EventTerminalReply(now_ms: 0, wall_time_ms: 0,
                terminal_id: id, bytes_base64: bytes.base64EncodedString())))
        }
        if let old = terminals.updateValue(vt, forKey: id) { Task { await old.close() } }
        return vt
    }

    /// Detaches the pump (the daemon session keeps running) and frees the local VT.
    func closeTerminal(_ id: String, _ vt: TerminalVT) async {
        if terminals[id] === vt {
            terminals[id] = nil
            if !stopped {
                // A rejection leaves nothing to undo; a fatal error already published the failure.
                try? send(.terminal_detach(EventTerminalDetach(now_ms: 0, wall_time_ms: 0,
                    intent_id: UUID().uuidString, terminal_id: id)))
            }
        }
        await vt.close()
    }

    /// Sends `terminal_create`. Every committed change lists all terminal selectors,
    /// so the only new selector after this batch is the new session's row. The VT is
    /// registered in the same actor turn, so its first output cannot miss it.
    func createTerminal(_ event: EventTerminalCreate, replies: Bool) throws -> TerminalCreation {
        let before = Set(terminalViews.keys)
        try send(.terminal_create(event))
        for (selector, data) in terminalViews where !before.contains(selector) {
            if let id = (try? JSONDecoder().decode(TerminalQuery.self, from: data))?.data?.terminal_id {
                return .created(id, register(id, replies: replies))
            }
        }
        let operations = (try? core.query("operations")).flatMap { try? JSONDecoder().decode(OperationsQuery.self, from: $0) }
        return .failed(operations?.data?.items.first { $0.intent_id == event.intent_id }?.error?.code)
    }

    /// Resolves the grid size from the terminal view (terminal.md: query before
    /// recreating the VT), applies off the core actor, then reports `terminal_applied`.
    private func terminalOutput(_ effect: EffectTerminalOutput, emit: @escaping (Event) -> Void) {
        func applied(_ result: TerminalApplied) -> Event {
            .terminal_applied(EventTerminalApplied(now_ms: 0, wall_time_ms: 0, effect_id: effect.effect_id,
                generation: effect.generation, terminal_id: effect.terminal_id, grid_revision: result.gridRevision,
                error: result.error.map { PlatformFailure(code: $0) }))
        }
        guard let vt = terminals[effect.terminal_id], let bytes = Data(base64Encoded: effect.bytes_base64) else {
            emit(applied(TerminalApplied(gridRevision: "0", error: .unavailable)))
            return
        }
        let view = (try? core.query(terminalSelector(effect.terminal_id)))
            .flatMap { try? JSONDecoder().decode(TerminalQuery.self, from: $0) }?.data
        let cols = view?.cols ?? 80, rows = view?.rows ?? 24
        Task {
            let result = await vt.apply(reset: effect.reset, bytes: bytes, cols: cols, rows: rows)
            emit(applied(result))
        }
    }

    func shutdown() throws {
        if !stopped { try send(.shutdown(EventShutdown(now_ms: 0, wall_time_ms: 0))) }
    }
    private func receive(_ event: Event) {
        guard !stopped else { return }
        do { try send(event, allowRejected: true) }
        catch CoreBridgeError.rejected { /* Stale or late async completion rejected cleanly; host remains usable. */ }
        catch { /* send publishes a fixed, non-sensitive failure. */ }
    }
    private func dispatch(_ effects: [Effect]) throws {
        var updates: [String: Data] = [:]
        let continuation = self.continuation
        let emit: (Event) -> Void = { continuation.yield($0) }
        var threads: [String: ThreadSnapshot] = [:]
        for effect in effects {
            switch effect {
            case .set_timer(let value):
                timers.removeValue(forKey: value.timer_id)?.task.cancel()
                let token = UUID()
                let task = Task {
                    do { try await Task.sleep(nanoseconds: UInt64(value.delay_ms) * 1_000_000) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    emit(.timer_fired(EventTimerFired(now_ms: 0, wall_time_ms: 0,
                         timer_id: value.timer_id, generation: value.generation)))
                    if self.timers[value.timer_id]?.id == token {
                        self.timers.removeValue(forKey: value.timer_id)
                    }
                }
                timers[value.timer_id] = (token, task)
            case .cancel_timer(let value): timers.removeValue(forKey: value.timer_id)?.task.cancel()
            case .secure_store_get, .secure_store_put, .secure_store_delete:
                emit(storage.execute(effect))
            case .state_changed(let value):
                for selector in value.scopes {
                    let data: Data
                    if selector.hasPrefix("thread:") {
                        let snapshot = try threadCache.read(selector, query: core.query)
                        threads[selector] = snapshot
                        data = snapshot.bytes
                    } else {
                        data = try core.query(selector)
                        if selector == "hosts", let hosts = try? JSONDecoder().decode(HostsQuery.self, from: data),
                           hosts.data?.items.contains(where: { ["signing_out", "signed_out"].contains($0.auth_state) }) == true {
                            threadCache.clear()
                            threads.removeAll()
                        }
                    }
                    updates[selector] = data
                    if selector.hasPrefix("terminal:") { terminalViews[selector] = data }
                }
            // Alerts arrive by push; the lists show the same state while the app is open.
            case .notify: break
            case .log: break // No effect fields are sent to platform logs.
            case .terminal_output(let value): terminalOutput(value, emit: emit)
            default: transport.execute(effect, emit: emit)
            }
        }
        if !updates.isEmpty {
            let previous = publication
            publication = Task { await previous?.value; await store.apply(updates, threads: threads) }
        }
    }
    private func finish() {
        stopped = true
        continuation.finish()
        pump?.cancel()
        pump = nil
        timers.values.forEach { $0.task.cancel() }
        timers.removeAll()
        transport.stop()
        threadCache.clear()
        core.close()
        let open = Array(terminals.values)
        terminals.removeAll()
        for vt in open { Task { await vt.close() } }
    }
    deinit {
        if !stopped {
            // Explicit shutdown is preferred. Dropping a host still seals the
            // native lifecycle before tearing down all owned platform work.
            let event = Event.shutdown(EventShutdown(
                now_ms: max(lastNowMs, uptimeMs()),
                wall_time_ms: Int64(Date().timeIntervalSince1970 * 1000)))
            if let bytes = try? JSONEncoder().encode(event) { _ = try? core.handle(bytes) }
        }
        continuation.finish()
        pump?.cancel()
        timers.values.forEach { $0.task.cancel() }
        transport.stop()
        core.close()
    }
}
