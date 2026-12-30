import Foundation
import Observation

/// Encodes the core's revision-1 thread identity exactly like `chat.selectorFor`.
func chatSelector(_ prefix: String, _ workspaceID: String, _ threadID: String) -> String {
    encodedSelector(prefix, [workspaceID, threadID])
}

/// Encodes a `subagent:` selector `[workspaceID, threadID, ...refs]`.
func subagentSelector(_ workspaceID: String, _ threadID: String, _ refs: [String]) -> String {
    encodedSelector("subagent", [workspaceID, threadID] + refs)
}

private func encodedSelector(_ prefix: String, _ parts: [String]) -> String {
    let json = (try? JSONSerialization.data(withJSONObject: parts, options: [.withoutEscapingSlashes])) ?? Data()
    let hex = Array("0123456789ABCDEF")
    var out = prefix + ":"
    for byte in json {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "~"):
            out.append(Character(UnicodeScalar(byte)))
        default:
            out.append("%")
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 15)])
        }
    }
    return out
}

struct TranscriptState {
    var browse = BrowseState()
    var thread: ChatThreadView?
    /// The core offers Stop for this chat (its composer projection's `can_stop`).
    var stopOffered = false
    /// Error code of the latest failed `focus` receipt, e.g. `unavailable` or `thread_unavailable`.
    var focusError: String?
    var stopSending = false
    var fatal = false

    var turn: ChatTurn? { thread?.turn.flatMap { activeTurn($0.status) ? $0 : nil } }
    /// The core handle or this host's session died and needs reopening.
    var unavailable: Bool { fatal || browse.fatal || browse.row?.fatal == true }
    var canStop: Bool { stopOffered && turn?.stop_pending == false && !stopSending }
    var stopping: Bool { turn?.stop_pending == true || stopSending }
}

/// Transcript-level banner: host gates first (shared with browse), then this thread's own error.
func transcriptBanner(_ state: TranscriptState, _ nowMs: Int64, sendError: LocalError? = nil, sendNotice: String? = nil) -> Banner? {
    let browse = state.browse
    if state.unavailable { return Banner(text: "Connection unavailable. Tap Retry to reconnect.", action: .retry, error: true) }
    if needsPairing(browse) {
        return Banner(text: "This \(localDeviceModel) isn't paired with \(browse.row?.saved.label ?? "this host").", action: .hosts, error: true)
    }
    var gates = browse
    if state.thread != nil {
        gates.home = nil
        gates.workspaces = nil
    }
    gates.savedAtMs = nil
    // Host gates first; the slim "Reconnecting…" capsule yields to this thread's own error. A
    // lasting loss is the offline strip (`transcriptOfflineLine`), not a red card.
    var host = transcriptOfflineLine(state) == nil ? browseBanner(gates, nowMs) : nil
    if host?.slim == true, let name = browse.row?.saved.label ?? browse.host?.label {
        host = Banner(text: "Reconnecting to \(name)… · sending waits", slim: true)
    }
    if let host, !host.slim { return host }
    // A failed approval decision is also mirrored into the thread error; the approval card reports it.
    if let error = state.thread?.error, state.thread?.page.loading != true, !sameError(error, state.thread?.approval?.error),
       !isSendFailure(error, thread: state.thread, sendError: sendError, sendNotice: sendNotice) {
        if error.code == "reply_save_failed" || error.code == "turn_updates_delayed" {
            return Banner(text: error.message, action: .retry, error: true)
        }
        // A loaded chat didn't fail to load; only an empty one gets that wording.
        let loaded = state.thread?.rows.isEmpty == false
        let lead = loaded ? "Something went wrong in this chat." : "Couldn't load this chat."
        return Banner(text: "\(lead) \(error.message)".trimmingCharacters(in: .whitespaces), action: .retry, error: true)
    }
    return host
}

/// The thread's error is a send's (an attachment upload or a message the host refused): the
/// composer already reports it next to the draft, so the transcript shows no banner (I6-3).
func isSendFailure(_ error: LocalError, thread: ChatThreadView?, sendError: LocalError?, sendNotice: String?) -> Bool {
    if let sendError, sameError(error, sendError) { return true }
    if let sendNotice, sendNotice == error.message { return true }
    return thread?.rows.last(where: { $0.role == "user" })?.delivery == "failed"
}

/// The owning device is offline or unreachable after the core's notice: the chat stays readable
/// from what the core already holds, the composer keeps its draft, and Send waits (the core's
/// `can_send` needs a ready connection; nothing is queued). Nil while connected, during the quiet
/// reconnect window, and for gates that need the user (pairing, identity, update).
func transcriptOfflineLine(_ state: TranscriptState) -> String? {
    let browse = state.browse
    guard !state.unavailable, !needsPairing(browse), let host = browse.host, host.auth_state != "loading",
          host.auth_state != "repair_required", host.trust_proposal == nil, !host.update_required,
          host.connection_notice, host.connection != "ready" else { return nil }
    guard !browse.networkAvailable || ["failed", "reconnecting", "offline"].contains(host.connection) else { return nil }
    let name = browse.row?.saved.label ?? host.label
    let cached = state.thread?.rows.isEmpty == false
    return cached ? "\(name) is offline · showing cached messages · sending waits until it reconnects"
        : "\(name) is offline · sending waits until it reconnects"
}

enum TranscriptPlaceholder: Equatable { case loading, missing, offline, empty, error }

func transcriptPlaceholder(_ state: TranscriptState) -> TranscriptPlaceholder? {
    let thread = state.thread
    let host = state.browse.host
    let syncError = state.browse.workspaces?.error != nil || state.browse.home?.error != nil
    if let thread, !thread.rows.isEmpty { return nil }
    if thread?.page.loading == true { return .loading }
    if thread?.error != nil { return .error }
    if state.turn != nil { return .loading }
    if let thread, !thread.page.loading { return .empty }
    if state.focusError == "thread_unavailable" { return .missing }
    if state.unavailable || !state.browse.networkAvailable || host?.phase == "failed" || needsPairing(state.browse)
        || transcriptOfflineLine(state) != nil { return .offline }
    if syncError || (state.focusError != nil && state.focusError != "unavailable") { return .error }
    if state.focusError == "unavailable" { return .offline }
    return .loading
}

/// Bounded LRU keyed by source text.
final class RenderLRU<V> {
    private let capacity: Int
    private var entries: [String: (value: V, tick: Int)] = [:]
    private var tick = 0
    init(_ capacity: Int) { self.capacity = capacity }
    subscript(key: String) -> V? {
        get {
            guard let entry = entries[key] else { return nil }
            tick += 1
            entries[key] = (entry.value, tick)
            return entry.value
        }
        set {
            guard let newValue else { entries[key] = nil; return }
            tick += 1
            entries[key] = (newValue, tick)
            if entries.count > capacity, let oldest = entries.min(by: { $0.value.tick < $1.value.tick })?.key {
                entries[oldest] = nil
            }
        }
    }
}

private struct UtilitySelector: Encodable {
    let utility: String
    let text: String
    var language: String?
    var streaming: Bool? = nil
}

private func utilitySelector(_ utility: String, _ text: String, language: String? = nil, streaming: Bool? = nil) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    let data = (try? encoder.encode(UtilitySelector(utility: utility, text: text, language: language, streaming: streaming))) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

/// Decodes a utility reply off the main actor.
private func decodeDetached<T>(_ data: Data, _ transform: @escaping (Data) throws -> T?) async -> T? {
    await Task.detached(priority: .userInitiated) { try? transform(data) }.value ?? nil
}

/// One chat thread of the selected host. The transcript, page, turn and composer all come from the
/// core's `thread:` / `composer:` projections; this class only turns UI actions into intents.
/// Message bodies are never logged or persisted here.
@MainActor @Observable
final class TranscriptModel: DiffRenderSource {
    static let unfocusDelay: TimeInterval = 0.5
    /// The core caps utility input at 64 KiB; larger bodies render as plain text.
    static let maxRenderSelector = 72 * 1024
    /// `diff_index` only frames records; the core bounds it by the 1 MiB query selector.
    static let maxIndexSelector = 1024 * 1024

    let workspaceID: String
    let threadID: String
    let threadSelector: String
    let composerSelector: String

    private(set) var thread: ChatThreadView?
    /// The core's composer projection as last published; screens read `input.view`. Not observed: every
    /// draft save changes it, and `state` (which the whole chat screen reads) needs only `stopOffered`.
    @ObservationIgnored private(set) var composer: ChatComposerView? {
        didSet { if stopOffered != (composer?.can_stop == true) { stopOffered = composer?.can_stop == true } }
    }
    private(set) var stopOffered = false
    /// Renderable items, rebuilt once per thread projection (never per frame).
    private(set) var items: [TranscriptItem] = []
    /// Reply: a quoted message to scroll to; the transcript list takes it.
    private(set) var revealRequest: TranscriptReveal?

    /// Scrolls to the quoted message when it is among the loaded rows; false when it isn't
    /// (the quote then says "Earlier message not loaded").
    func reveal(messageID: String) -> Bool {
        guard let id = transcriptItemID(forMessage: messageID, in: items) else { return false }
        revealRequest = TranscriptReveal(itemID: id)
        return true
    }

    func revealHandled() { revealRequest = nil }
    /// Bumped on every send from this phone: the transcript follows it to the bottom even when the
    /// turn fails at once and its row never shows as "Sending" (I8-4).
    private(set) var ownSends = 0
    func noteOwnSend() { ownSends += 1 }
    /// Failed messages the user removed (S19); the core drops them on its next read or send.
    private(set) var removedFailures: Set<String> = []
    func removeFailed(_ rowID: String) {
        removedFailures.insert(rowID)
        items = items.filter { item in
            if case .message(let row) = item { return !removedFailures.contains(row.id) }
            return true
        }
    }
    private(set) var focusError: String?
    private(set) var stopSending = false
    private(set) var fatal = false
    @ObservationIgnored private(set) var approvals: ApprovalController!
    /// The cards the user opened in this chat; outlives this model (see `OpenedCards`).
    var disclosure: DisclosureStore {
        OpenedCards.of(host: boundHostID ?? browse.hostID, workspace: workspaceID, thread: threadID, view: cardView)
    }
    /// Set when this model shows a subagent: its rows are numbered, so each keeps its own opened cards.
    @ObservationIgnored private let cardView: [String]
    let questions = QuestionFeed()
    @ObservationIgnored lazy var input = ComposerModel(chat: self)

    @ObservationIgnored let browse: BrowseModel
    @ObservationIgnored private let unfocusDelay: TimeInterval
    @ObservationIgnored private(set) var host: CoreHost?
    @ObservationIgnored private var boundHostID: String?
    @ObservationIgnored private var boundSession: ObjectIdentifier?
    @ObservationIgnored private var bound = false
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var focused = false
    @ObservationIgnored private var focusIntent: String?
    @ObservationIgnored private var focusEpoch = -1
    /// The ready epoch of the last focus taken back from another screen (one take-back per epoch).
    @ObservationIgnored private var reclaimEpoch = -1
    @ObservationIgnored private var readyEpoch = 0
    @ObservationIgnored private var lastReady = false
    @ObservationIgnored private var lastSyncReady = false
    @ObservationIgnored private var lastCatalogHasThread = false
    @ObservationIgnored private var lastGate: Gate?
    @ObservationIgnored private var unfocusTask: Task<Void, Never>?
    @ObservationIgnored private var requestedCursor: String?
    @ObservationIgnored private var decodeTask: Task<Void, Never>?
    @ObservationIgnored private var threadSnapshot: ThreadSnapshot?
    @ObservationIgnored private var threadData: Data?
    @ObservationIgnored private var composerData: Data?
    @ObservationIgnored private var sends: AsyncStream<(CoreHost, Event, ((Bool) -> Void)?)>.Continuation?
    @ObservationIgnored private var sender: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private(set) var closed = false

    @ObservationIgnored private let markdownCache = RenderLRU<RenderResult<[MdBlock]>>(256)
    @ObservationIgnored private let highlightCache = RenderLRU<RenderResult<[RenderSpan]>>(64)
    @ObservationIgnored private let diffCache = RenderLRU<RenderResult<DiffView>>(32)
    @ObservationIgnored private let indexCache = RenderLRU<RenderResult<DiffIndexView>>(16)

    /// This thread is the companion chat the core keeps tailing (`chat_watch`): it streams without
    /// focus, so it never takes focus back from another screen.
    private var watchedHere: Bool { ChatWatchClaim.watched == workspaceID + "/" + threadID }

    private struct Gate: Equatable {
        var visible: Bool
        var ready: Bool
        var syncReady: Bool
        var settling: Bool
        var failure: String?
        var catalogHasThread = false
        var missingProjection = false
        /// Another screen's model holds the core's single focus while this one still thinks it has it.
        var claimLost = false
    }

    init(browse: BrowseModel, workspaceID: String, threadID: String, unfocusDelay: TimeInterval = TranscriptModel.unfocusDelay,
         outcomeDelay: TimeInterval = ApprovalController.outcomeDelay, cardView: [String] = []) {
        self.browse = browse
        self.cardView = cardView
        self.workspaceID = workspaceID
        self.threadID = threadID
        self.unfocusDelay = unfocusDelay
        threadSelector = chatSelector("thread", workspaceID, threadID)
        composerSelector = chatSelector("composer", workspaceID, threadID)
        approvals = ApprovalController(workspaceID: workspaceID, threadID: threadID, host: { [weak self] in self?.host },
            operations: { [weak self] in self?.store?.operations?.data?.items }, outcomeDelay: outcomeDelay)
        // Seed synchronously from the host's already-cached projection so warm reopen renders Frame 1
        // with zero "Loading conversation…" flash.
        if let hostID = browse.hostID, let initialStore = browse.hosts.session(hostID)?.store {
            if let snapshot = initialStore.threadViews[threadSelector], let cached = snapshot.query.data {
                threadSnapshot = snapshot
                threadData = initialStore.snapshots[threadSelector]
                thread = cached
                items = transcriptItems(cached)
            }
            if let compBytes = initialStore.snapshots[composerSelector] {
                composer = (try? JSONDecoder().decode(ComposerQuery.self, from: compBytes))?.data
                stopOffered = composer?.can_stop == true // `didSet` doesn't run inside `init`.
            }
        }
    }

    var state: TranscriptState {
        TranscriptState(browse: browse.state, thread: thread, stopOffered: stopOffered, focusError: focusError,
                        stopSending: stopSending, fatal: fatal)
    }

    /// A linked chat by its local thread id, preferring this chat's workspace (child notification cards).
    func linkedThread(_ id: String) -> ThreadSummary? {
        let workspaces = browse.state.workspaces?.items ?? []
        return workspaces.first { $0.workspace_id == workspaceID }?.threads.first { $0.thread_id == id }
            ?? workspaces.lazy.flatMap(\.threads).first { $0.thread_id == id }
    }

    /// Queries the read-only provider subagent transcript view from `client_core`.
    func querySubagent(refs: [String]) async -> ChatSubagentView? {
        guard !refs.isEmpty else { return nil }
        guard let activeHost = host ?? (boundHostID.flatMap { browse.hosts.session($0)?.host }) else { return nil }
        guard let raw = try? await activeHost.query(subagentSelector(workspaceID, threadID, refs)) else { return nil }
        return (try? JSONDecoder().decode(SubagentQuery.self, from: raw))?.data
    }

    var latestOperations: [CoreOperation] { store?.operations?.data?.items ?? [] }
    private var store: CoreViewStore? { browse.hosts.session(boundHostID)?.store }

    func start() {
        guard !started, !closed else { return }
        started = true
        let (stream, continuation) = AsyncStream<(CoreHost, Event, ((Bool) -> Void)?)>.makeStream()
        sends = continuation
        // One ordered lane, so a focus never overtakes an unfocus sent before it.
        sender = Task { [weak self] in
            for await (host, event, done) in stream {
                let ok = await self?.deliver(host, event) ?? false
                done?(ok)
            }
        }
        track()
        reevaluate()
    }

    /// The screen is on display; focus (and so K-17 attention clearing) follows it.
    func setVisible(_ shown: Bool) {
        visible = shown
        reevaluate()
    }

    /// Final teardown: releases focus this model still owns (detached, so it outlives the model).
    func stop() {
        guard !closed else { return }
        closed = true
        unfocusTask?.cancel()
        opening?.cancel()
        sends?.finish()
        if focused, let host, FocusClaim.owner == ObjectIdentifier(self) {
            FocusClaim.owner = nil
            Task { try? await host.send(Self.unfocusEvent()) }
        }
        focused = false
    }

    /// Explicit user retry: reopens a dead host or retries host sync when needed, and re-focuses
    /// to reload the newest page and restart the live tail.
    func retry() {
        let hostView = browse.state.host
        if let id = browse.hostID, state.unavailable || host == nil || !ready(hostView) {
            browse.hosts.retry(id)
        }
        guard let host, !state.unavailable else { return }
        requestedCursor = nil
        sendFocus(host)
    }

    private(set) var findFocus = 0
    func openFind() {
        guard let host, thread != nil else { return }
        findFocus += 1
        enqueue(host, .chat_find_open(EventChatFindOpen(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
            workspace_id: workspaceID, thread_id: threadID)))
    }
    func queryFind(_ query: String, _ matchCase: Bool, _ tools: Bool) {
        guard let host else { return }
        enqueue(host, .chat_find_query(EventChatFindQuery(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
            workspace_id: workspaceID, thread_id: threadID, query: query, case_sensitive: matchCase, include_tools: tools)))
    }
    func stepFind(_ direction: ChatFindDirection) {
        guard let host else { return }
        enqueue(host, .chat_find_step(EventChatFindStep(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
            workspace_id: workspaceID, thread_id: threadID, direction: direction.rawValue)))
    }
    func closeFind() {
        guard let host else { return }
        enqueue(host, .chat_find_close(EventChatFindClose(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
            workspace_id: workspaceID, thread_id: threadID)))
    }
    func loadNewer() {
        guard let host, let page = thread?.page, page.has_newer, !page.loading, page.newer_cursor != nil else { return }
        enqueue(host, .thread_load_newer(EventThreadLoadNewer(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
            workspace_id: workspaceID, thread_id: threadID)))
    }
    func jumpToLatest() {
        guard let host else { return }
        requestedCursor = nil
        enqueue(host, .jump_to_latest(EventJumpToLatest(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
            workspace_id: workspaceID, thread_id: threadID)))
    }

    /// Requests the next older page once per cursor; the core rejects overlapping pages anyway.
    func loadOlder(force: Bool = false) {
        guard let host, let page = thread?.page, page.has_older, !page.loading, let cursor = page.cursor else { return }
        if !force && requestedCursor == cursor { return }
        requestedCursor = cursor
        enqueue(host, .thread_load_older(EventThreadLoadOlder(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
            workspace_id: workspaceID, thread_id: threadID)))
    }

    /// Stop uses the core's own active turn id; a second tap while stopping is ignored.
    func stopTurn() {
        let current = state
        guard let host, let turn = current.turn, current.canStop else { return }
        stopSending = true
        enqueue(host, .turn_cancel(EventTurnCancel(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
            workspace_id: workspaceID, thread_id: threadID, turn_id: turn.turn_id))) { [weak self] _ in
            self?.stopSending = false
        }
    }

    // MARK: Binding

    /// (Re)binds to the selected host's session; a host switch resets everything.
    private func bind() {
        let id = browse.hostID
        let session = browse.hosts.session(id)
        let identity = session.map(ObjectIdentifier.init)
        if bound && id == boundHostID && identity == boundSession { return }
        bound = true
        boundHostID = id
        boundSession = identity
        opening?.cancel()
        unfocusTask?.cancel()
        host = nil
        focused = false
        focusIntent = nil
        focusEpoch = -1
        readyEpoch = 0
        requestedCursor = nil
        lastGate = nil
        lastReady = false
        lastSyncReady = false
        lastCatalogHasThread = false
        // Re-seed synchronously from the bound session's already-cached projection so warm
        // reopens render Frame 1 without wiping init()'s seeded rows or flashing "Loading…".
        if let store = session?.store {
            if let snapshot = store.threadViews[threadSelector], let cached = snapshot.query.data {
                let raw = store.snapshots[threadSelector]
                if threadSnapshot !== snapshot || threadData != raw || thread == nil {
                    threadSnapshot = snapshot
                    threadData = raw
                    thread = cached
                    items = removedFailures.isEmpty ? transcriptItems(cached) : transcriptItems(cached).filter { item in
                        if case .message(let row) = item { return !(row.delivery == "failed" && removedFailures.contains(row.id)) }
                        return true
                    }
                }
            } else {
                threadData = nil
                threadSnapshot = nil
                if thread != nil { thread = nil }
                if !items.isEmpty { items = [] }
            }
            if let compBytes = store.snapshots[composerSelector] {
                if composerData != compBytes || composer == nil {
                    composerData = compBytes
                    composer = (try? JSONDecoder().decode(ComposerQuery.self, from: compBytes))?.data
                    input.adopt(composer)
                }
            } else {
                composerData = nil
                if composer != nil { composer = nil }
            }
        } else {
            threadData = nil
            threadSnapshot = nil
            composerData = nil
            if thread != nil { thread = nil }
            if composer != nil { composer = nil }
            if !items.isEmpty { items = [] }
        }
        if focusError != nil { focusError = nil }
        if fatal { fatal = false }
        approvals.reset()
        questions.bind(to: session)
        // A missing session surfaces through `BrowseState.fatal`.
        guard let session else { return }
        if let existingHost = session.host {
            self.host = existingHost
            return
        }
        opening = Task { [weak self] in
            await session.start()
            guard let self, !Task.isCancelled, !self.closed, self.boundSession == identity else { return }
            guard let host = session.host else { self.fatal = true; return }
            self.host = host
            self.reevaluate()
        }
    }

    /// Re-runs `reevaluate` after any change to what it reads (store publications included).
    private func track() {
        guard !closed else { return }
        withObservationTracking {
            let session = browse.hosts.session(browse.hostID)
            let b = browse.state
            _ = (b.hostID, b.fatal, b.networkAvailable, b.host?.phase, b.host?.auth_state, b.host?.sync_state,
                 b.host?.trust_proposal != nil, b.host?.update_required, session?.host != nil)
            if let store = session?.store {
                _ = (store.threadViews[threadSelector], store.snapshots[threadSelector], store.snapshots[composerSelector],
                     store.hosts?.revision, store.workspaces?.revision, store.operations?.revision, store.failed)
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.track()
                self?.reevaluate()
            }
        }
    }

    /// One decode at a time, off the UI thread. Superseded snapshots never publish.
    private func scheduleThreadDecode() {
        guard decodeTask == nil else { return }
        decodeTask = Task { [weak self] in
            guard let self else { return }
            while !self.closed {
                let bytes = self.threadData
                let snapshot = self.threadSnapshot
                let identity = self.boundSession
                let decoded = await Task.detached(priority: .userInitiated) {
                    let thread = snapshot?.query.data ?? bytes.flatMap { try? JSONDecoder().decode(ThreadQuery.self, from: $0) }?.data
                    return (thread, thread.map(transcriptItems) ?? [])
                }.value
                guard !self.closed else { break }
                if identity != self.boundSession { continue }
                if self.threadData == nil && self.threadSnapshot == nil && (bytes != nil || snapshot != nil) { continue }
                self.thread = decoded.0
                let removed = self.removedFailures
                self.items = removed.isEmpty ? decoded.1 : decoded.1.filter { item in
                    if case .message(let row) = item { return !(row.delivery == "failed" && removed.contains(row.id)) }
                    return true
                }
                self.approvals.update(thread: self.thread)
                // Publish completed work even if another page arrived during preparation. Dropping
                // every superseded result can hide all text until a busy stream finally stops.
                if bytes == self.threadData && snapshot === self.threadSnapshot { break }
            }
            self.decodeTask = nil
        }
    }

    private func reevaluate() {
        guard started, !closed else { return }
        bind()
        guard let host, let store else { return }
        if store.failed && !fatal { fatal = true }
        let threadBytes = store.snapshots[threadSelector]
        let snapshot = store.threadViews[threadSelector]
        if threadBytes != threadData || snapshot !== threadSnapshot {
            threadData = threadBytes
            threadSnapshot = snapshot
            scheduleThreadDecode()
        }
        let composerBytes = store.snapshots[composerSelector]
        if composerBytes != composerData {
            composerData = composerBytes
            composer = composerBytes.flatMap { try? JSONDecoder().decode(ComposerQuery.self, from: $0) }?.data
            // Adopt once per core publication, outside SwiftUI rendering. Encoding
            // unordered JSON in an onChange key caused a render/adopt feedback loop.
            input.adopt(composer)
        }
        input.settleSelection(store.operations?.data?.items ?? [])
        approvals.settle(operations: store.operations?.data?.items)

        let b = browse.state
        let catalogHasThread = (store.workspaces?.data?.items ?? b.workspaces?.items ?? []).contains { ws in
            ws.workspace_id == workspaceID && ws.threads.contains { $0.thread_id == threadID }
        }
        let missingProjection = thread == nil || composer == nil
        let gate = Gate(visible: visible, ready: ready(b.host), syncReady: b.host?.sync_state == "ready",
                        settling: settling(b.host, network: b.networkAvailable),
                        failure: failure(store.operations),
                        catalogHasThread: catalogHasThread,
                        missingProjection: missingProjection,
                        claimLost: focused && FocusClaim.owner != ObjectIdentifier(self) && !watchedHere)
        guard gate != lastGate else { return }
        lastGate = gate
        unfocusTask?.cancel()
        if (gate.ready && !lastReady) || (gate.syncReady && !lastSyncReady) || (gate.catalogHasThread && !lastCatalogHasThread) {
            readyEpoch += 1
        }
        lastReady = gate.ready
        lastSyncReady = gate.syncReady
        lastCatalogHasThread = gate.catalogHasThread
        if focusError != gate.failure { focusError = gate.failure }
        if gate.visible {
            // Each intent spends a core receipt: wait out an in-flight connection instead of
            // spending one on a certain rejection, and re-focus only after a rejected focus or
            // missing projection *and* a fresh ready/sync/catalog edge so this can never loop.
            if !focused && !gate.settling { sendFocus(host) }
            else if focused && !gate.settling && readyEpoch > focusEpoch && (gate.failure != nil || gate.missingProjection) { sendFocus(host) }
            else if shouldReclaimFocus(visible: gate.visible, focused: focused, claimLost: gate.claimLost,
                                       released: FocusClaim.owner == nil, settling: gate.settling,
                                       readyEpoch: readyEpoch, reclaimEpoch: reclaimEpoch) {
                // Another screen took the core's focus (so this thread stopped tailing) while this one
                // is still on screen. The companion's chat streams through `chat_watch` instead and never
                // gets here; for any other chat take focus back: freely once the other screen let go,
                // otherwise once per ready epoch so two visible screens never ping-pong.
                reclaimEpoch = readyEpoch
                sendFocus(host)
            }
        } else if focused {
            let delay = UInt64(unfocusDelay * 1_000_000_000)
            let owner = ObjectIdentifier(self)
            unfocusTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else { return }
                if let self { self.sendUnfocus(host) }
                else if FocusClaim.owner == owner {
                    // The screen is gone; its focus still must not outlive it.
                    FocusClaim.owner = nil
                    try? await host.send(Self.unfocusEvent())
                }
            }
        }
    }

    /// Paired, online and still connecting or syncing. Offline, failed or trust-blocked hosts are
    /// not settling: focus is sent at once so K-17 attention still clears, then retried when ready.
    private func settling(_ view: HostView?, network: Bool) -> Bool {
        guard let view else { return true }
        if !network || view.auth_state != "paired" || view.update_required || view.trust_proposal != nil { return false }
        if ["failed", "awaiting_trust"].contains(view.phase) { return false }
        return !ready(view)
    }

    private func ready(_ view: HostView?) -> Bool {
        guard let view else { return false }
        return view.phase == "ready" && view.auth_state == "paired" && ["ready", "stale"].contains(view.sync_state)
    }

    private func failure(_ query: OperationsQuery?) -> String? {
        guard let id = focusIntent, let op = query?.data?.items.first(where: { $0.intent_id == id }) else { return nil }
        return op.state == "failed" ? (op.error?.code ?? "failed") : nil
    }

    // MARK: Intents

    private static func unfocusEvent() -> Event {
        .focus(EventFocus(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString, workspace_id: nil, thread_id: nil, terminal_id: nil))
    }

    private func sendFocus(_ host: CoreHost) {
        let id = UUID().uuidString
        focusIntent = id
        focused = true
        focusEpoch = readyEpoch
        FocusClaim.owner = ObjectIdentifier(self)
        enqueue(host, .focus(EventFocus(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: workspaceID,
                                        thread_id: threadID, terminal_id: nil))) { [weak self] ok in
            guard let self, !ok, self.focusIntent == id else { return }
            self.focused = false
        }
    }

    private func sendUnfocus(_ host: CoreHost) {
        focused = false
        guard FocusClaim.owner == ObjectIdentifier(self) else { return }
        FocusClaim.owner = nil
        enqueue(host, Self.unfocusEvent())
    }

    private func enqueue(_ host: CoreHost, _ event: Event, done: ((Bool) -> Void)? = nil) {
        guard let sends else { done?(false); return }
        if case .terminated = sends.yield((host, event, done)) { done?(false) }
    }

    /// A rejected intent leaves the host usable; any other error means it failed.
    private func deliver(_ host: CoreHost, _ event: Event) async -> Bool {
        do {
            try await host.send(event)
            return true
        } catch CoreBridgeError.rejected {
            return false
        } catch {
            if !fatal { fatal = true }
            return false
        }
    }

    // MARK: K-11 rendering utilities (pure core queries; work offline)

    func cachedMarkdown(_ text: String) -> RenderResult<[MdBlock]>? { markdownCache[text] }

    func markdown(_ text: String) async -> RenderResult<[MdBlock]> {
        if let cached = markdownCache[text] { return cached }
        let result = RenderResult(await utility(host, utilitySelector("markdown", text)) { data in
            try JSONDecoder().decode(MarkdownQuery.self, from: data).data.map { markdownBlocks($0.nodes) }
        })
        if result.value != nil { markdownCache[text] = result }
        return result
    }

    /// Streaming tail render: uses `streaming: true` (stable hold + optimistic inline styles)
    /// and skips LRU cache insertion so ephemeral streaming prefixes never evict settled messages.
    func markdownStreaming(_ text: String) async -> RenderResult<[MdBlock]> {
        if let cached = markdownCache[text] { return cached }
        return RenderResult(await utility(host, utilitySelector("markdown", text, streaming: true)) { data in
            try JSONDecoder().decode(MarkdownQuery.self, from: data).data.map { markdownBlocks($0.nodes) }
        })
    }

    func cachedHighlight(_ code: String, language: String) -> RenderResult<[RenderSpan]>? { highlightCache[language + "\u{0}" + code] }

    func highlight(_ code: String, language: String) async -> RenderResult<[RenderSpan]> {
        let key = language + "\u{0}" + code
        if let cached = highlightCache[key] { return cached }
        let result = RenderResult(await utility(host, utilitySelector("highlight", code, language: language)) { data in
            try JSONDecoder().decode(HighlightQuery.self, from: data).data?.spans
        })
        if result.value != nil { highlightCache[key] = result }
        return result
    }

    /// Streaming code-block highlight: skips LRU insertion for ephemeral streaming code prefixes.
    func highlightStreaming(_ code: String, language: String) async -> RenderResult<[RenderSpan]> {
        let key = language + "\u{0}" + code
        if let cached = highlightCache[key] { return cached }
        return RenderResult(await utility(host, utilitySelector("highlight", code, language: language)) { data in
            try JSONDecoder().decode(HighlightQuery.self, from: data).data?.spans
        })
    }

    func cachedDiff(_ text: String) -> RenderResult<DiffView>? { diffCache[text] }

    func diff(_ text: String) async -> RenderResult<DiffView> {
        if let cached = diffCache[text] { return cached }
        let result = RenderResult(await utility(host, utilitySelector("diff", text)) { data in
            try JSONDecoder().decode(DiffQuery.self, from: data).data
        })
        if result.value != nil { diffCache[text] = result }
        return result
    }

    /// D-07: locates each file record of a (possibly large) VERDE_DIFF_V2 body so files render one at a time.
    func cachedIndex(_ body: String) -> RenderResult<DiffIndexView>? { indexCache[body] }

    func index(_ body: String) async -> RenderResult<DiffIndexView> {
        if let cached = indexCache[body] { return cached }
        let result = RenderResult(await utility(host, utilitySelector("diff_index", body), limit: Self.maxIndexSelector) { data in
            try JSONDecoder().decode(DiffIndexQuery.self, from: data).data
        })
        if result.value != nil { indexCache[body] = result }
        return result
    }

    private func utility<T>(_ host: CoreHost?, _ selector: String, limit: Int = TranscriptModel.maxRenderSelector,
                            _ transform: @escaping (Data) throws -> T?) async -> T? {
        guard selector.utf8.count <= limit else { return nil }
        if host?.supportsDirectRenderQuery ?? true {
            return await Task.detached(priority: .userInitiated) {
                guard let data = try? NativeHostCore.renderQuery(selector) else { return nil }
                return try? transform(data)
            }.value ?? nil
        }
        guard let host, let data = try? await host.query(selector) else { return nil }
        return await decodeDetached(data, transform)
    }
}

/// Whether a visible transcript whose focus another screen took should take it back: never while
/// settling; at once when the other screen released it; otherwise once per ready epoch.
func shouldReclaimFocus(visible: Bool, focused: Bool, claimLost: Bool, released: Bool, settling: Bool,
                        readyEpoch: Int, reclaimEpoch: Int) -> Bool {
    guard visible, focused, claimLost, !settling else { return false }
    return released || readyEpoch > reclaimEpoch
}
