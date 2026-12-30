import Foundation
import XCTest
@testable import VerdeApp

private final class SharedFixtureMarker {}

/// The Android test fixtures (d06/d07/d09), bundled by reference from
/// packages/mobile_android/app/src/test/resources/fixtures (see project.yml); never copied.
enum SharedFixtures {
    static func data(_ directory: String, _ file: String) -> Data {
        let name = (file as NSString).deletingPathExtension, ext = (file as NSString).pathExtension
        guard let url = Bundle(for: SharedFixtureMarker.self).url(forResource: name, withExtension: ext,
                                                                  subdirectory: "fixtures/\(directory)"),
              let data = try? Data(contentsOf: url) else { fatalError("missing shared fixture \(directory)/\(file)") }
        return data
    }
    static func text(_ directory: String, _ file: String) -> String { String(decoding: data(directory, file), as: UTF8.self) }
    static func thread(_ directory: String, _ name: String) -> ThreadQuery {
        try! JSONDecoder().decode(ThreadQuery.self, from: data(directory, "\(name).json"))
    }
    static func json(_ directory: String, _ file: String) -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: data(directory, file))) as? [[String: Any]] ?? []
    }
}

let chatWS = "chat-fixture-ws"
let chatThread = "chat-fixture-thread"

/// Recorded K-11 utility replies keyed by the exact query text (d06 render.json plus the d07
/// transcript diff_index reply).
enum RecordedRenders {
    static let entries: [[String: Any]] = SharedFixtures.json("d06", "render.json") + SharedFixtures.json("d07", "transcript-render.json")

    static func result(_ kind: String, _ text: String, language: String? = nil) -> Data? {
        let entry = entries.first { entry in
            guard let query = entry["query"] as? [String: Any] else { return false }
            return query["kind"] as? String == kind && query["text"] as? String == text &&
                (language == nil || query["language"] as? String == language)
        }
        guard let result = entry?["result"] else { return nil }
        return try? JSONSerialization.data(withJSONObject: result)
    }
}

/// Host/sync like BrowseTests plus the chat intents the transcript sends. `thread:`/`composer:`
/// answers are recorded core envelopes (d06 or d09); a network-id bump from the test stands in for
/// a tail response landing. Utility queries answer from the recorded K-11 results; bodies outside
/// the recording get a synthesized single-paragraph AST, counted in `fallbackRenders`.
final class ChatCore: HostCore {
    let events = EventLog()
    private let lock = NSLock()
    private let directory: String
    private var row: HostView
    private var _operations: [String: CoreOperation] = [:]
    private var order: [String] = []
    private var operationsChanged = false
    private var network = true
    private var sequence = 0
    private var _thread: String
    private var _composer = "composer-idle"
    private var draftView: ChatComposerView?
    private var manageView = ManageView(operations: [], directory: ManageDirectory(),
        new_chat: ManageNewChat(selection: ChatSelection(), catalogs: ChatCatalogs()),
        can_manage_workspaces: true, can_create_threads: true)
    var rejectDraft = false
    /// The core has no room for more staged file bytes.
    var rejectChunks = false
    /// Reply (`chat.reply_to.v1`): the composer projection's `can_reply` and pending `reply`
    /// (`composer_reply` saves or clears it); set them before launch.
    var canReply = false
    var reply: ChatReply?
    /// Rows appended to the recorded thread (e.g. a sent message with `reply_to`).
    var extraRows: [ChatRow] { get { locked { _extraRows } } set { locked { _extraRows = newValue; threadEdits += 1 } } }
    private var _extraRows: [ChatRow] = []
    private var threadEdits = 0
    /// Announce the lists, the thread and the composer only when they changed, as the real core
    /// does (`chat.scopes`). Off: every event announces them all.
    var announcesChangesOnly = false
    private var announced: [String: String] = [:]
    /// The recorded thread's turn with this status instead (e.g. one that has ended).
    var turnStatus: String? { get { locked { _turnStatus } } set { locked { _turnStatus = newValue } } }
    private var _turnStatus: String?
    var holdSelection = false
    var rejectSelection = false
    /// The `companion_skills` view this core answers; nil answers not found.
    var companionSkills: CompanionSkillsView? { get { locked { _companionSkills } } set { locked { _companionSkills = newValue } } }
    private var _companionSkills: CompanionSkillsView?
    /// The `companion_files` view this core answers; nil answers not found.
    var companionFiles: CompanionFilesView? { get { locked { _companionFiles } } set { locked { _companionFiles = newValue } } }
    private var _companionFiles: CompanionFilesView?
    /// `skill_open` (a chat's "Using skill" chip): the recorded skill's text, or the code it fails with.
    var skillText: String? { get { locked { _skillText } } set { locked { _skillText = newValue } } }
    var skillCode: String? { get { locked { _skillCode } } set { locked { _skillCode = newValue } } }
    private var _skillText: String? = "# Skill"
    /// `markdown` utility replies for exact texts (`nodes`), over the one-paragraph stand-in.
    var markdownNodes: [String: [MarkdownNode]] { get { locked { _markdownNodes } } set { locked { _markdownNodes = newValue } } }
    private var _markdownNodes: [String: [MarkdownNode]] = [:]
    private var _skillCode: String?
    private var openedSkill: OpenedSkill?
    private var heldSelection: EventComposerSelect?
    private var _afterFocus: String?
    private var _missing = false
    private var _ensured = false
    private var _utilityQueries = 0
    private var _fallbackRenders = 0
    private var _onDecide: ((ChatCore, String) -> Void)?

    init(_ saved: SavedHost, directory: String = "d06", thread: String = "thread-open") {
        self.directory = directory
        _thread = thread
        row = hostView(saved.id, saved.label, phase: "idle", sync: "empty")
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var thread: String { get { locked { _thread } } set { locked { _thread = newValue } } }
    var composer: String { get { locked { _composer } } set { locked { _composer = newValue } } }
    var afterFocus: String? { get { locked { _afterFocus } } set { locked { _afterFocus = newValue } } }
    var missing: Bool { get { locked { _missing } } set { locked { _missing = newValue } } }
    var ensured: Bool { get { locked { _ensured } } set { locked { _ensured = newValue } } }
    var utilityQueries: Int { locked { _utilityQueries } }
    var fallbackRenders: Int { locked { _fallbackRenders } }
    /// Runs under the core lock for `approval_decide` (defaults to a pending receipt + projection).
    var onDecide: ((ChatCore, String) -> Void)? { get { locked { _onDecide } } set { locked { _onDecide = newValue } } }
    /// The open approval's real text once `approval_text` asked for it; nil fails the intent.
    var approvalText: String? { get { locked { _approvalText } } set { locked { _approvalText = newValue } } }
    private var _approvalText: String?
    private var approvalTextRead = false
    var operations: [String: CoreOperation] { locked { _operations } }
    /// The host's runtime ID (what a quote's `reply_to.host_id` names); nil by default.
    var runtimeID: String? { get { locked { row.runtime_id } } set { locked { row.runtime_id = newValue } } }
    /// Only call from `onDecide` (already under the lock).
    func setOperation(_ id: String, _ state: String, _ error: LocalError? = nil) {
        if _operations[id] == nil { order.append(id) }
        operationsChanged = true
        _operations[id] = CoreOperation(intent_id: id, state: state, error: error)
    }
    func setThreadLocked(_ name: String) { _thread = name }
    func operation(_ id: String, _ state: String, _ error: LocalError? = nil) { locked { setOperation(id, state, error) } }

    /// The host took the pending send, or refused it.
    func completeSend(_ state: String = "succeeded", _ error: LocalError? = nil) {
        locked {
            guard let id = draftView?.send_operation?.intent_id else { return }
            draftView?.send_operation = CoreOperation(intent_id: id, state: state, error: error)
            if state == "succeeded" { draftView?.draft.attachments = [] }
            setOperation(id, state, error)
        }
    }

    /// How many `companion_transcript_save` intents fail before one is stored.
    var refuseSaves: Int { get { locked { _refuseSaves } } set { locked { _refuseSaves = newValue } } }
    private var _refuseSaves = 0

    func completeSelection() throws {
        lock.lock(); defer { lock.unlock() }
        guard let event = heldSelection else { return }
        heldSelection = nil
        try saveSelection(event)
    }
    private func saveSelection(_ event: EventComposerSelect) throws {
        if rejectSelection {
            setOperation(event.intent_id, "failed", LocalError(code: "invalid_selection", message: "That option isn't available for this model."))
        } else {
            var view = try draftView ?? JSONDecoder().decode(ComposerQuery.self, from: SharedFixtures.data("d06", "composer-idle.json")).data!
            view.selection = ChatSelection(provider: event.provider, model: event.model, effort: event.effort, access: event.access, speed: event.speed)
            draftView = view
            setOperation(event.intent_id, "succeeded")
        }
    }

    func handle(_ bytes: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        events.append(event)
        let hostBefore = try Self.stable(row)
        var effects: [Effect] = []
        func next() -> String { sequence += 1; return "e\(sequence)" }
        func connect() {
            guard row.lifecycle == .foreground, network else { return }
            row.phase = "connecting"; row.sync_state = "loading"
            effects.append(.set_timer(EffectSetTimer(effect_id: next(), generation: "1", timer_id: "sync", delay_ms: 10, purpose: "test")))
        }
        let online = row.phase == "ready"
        switch event {
        case .foreground: row.lifecycle = .foreground; connect()
        case .network_changed(let e):
            let was = network
            network = e.available
            if !network { row.phase = "disabled" } else if !was || row.phase != "ready" { connect() }
        case .timer_fired(let e):
            if e.timer_id == "sync" && row.phase == "connecting" { row.phase = "ready"; row.sync_state = "ready" }
            if e.timer_id == "older" { _thread = "thread-older" }
        case .focus(let e):
            if e.thread_id == nil { setOperation(e.intent_id, "succeeded") }
            else if _missing { setOperation(e.intent_id, "failed", LocalError(code: "thread_unavailable", message: "")) }
            // The real core ensures an empty, unloaded thread here; no rows either way.
            else if !online { setOperation(e.intent_id, "failed", LocalError(code: "unavailable", message: "")) }
            else {
                _ensured = true
                if let after = _afterFocus { _thread = after }
                setOperation(e.intent_id, "pending")
            }
        case .thread_load_older(let e):
            setOperation(e.intent_id, "pending")
            _thread = "thread-loading-older"
            effects.append(.set_timer(EffectSetTimer(effect_id: next(), generation: "1", timer_id: "older", delay_ms: 10, purpose: "test")))
        case .turn_cancel(let e):
            if _thread == "thread-streaming" || _thread == "thread-running" {
                setOperation(e.intent_id, "pending"); _thread = "thread-stopping"; _composer = "composer-stopping"
            } else {
                setOperation(e.intent_id, "failed", LocalError(code: "stale_turn", message: ""))
            }
        case .new_chat_select(let e):
            manageView.new_chat = ManageNewChat(workspace_id: e.workspace_id,
                selection: ChatSelection(provider: e.provider ?? "codex", model: e.model, effort: e.effort, access: e.access, speed: e.speed),
                providers: [ChatChoice(id: "codex", label: "Codex")], catalogs: ChatCatalogs(), can_create: true)
            setOperation(e.intent_id, "succeeded")
        case .thread_create(let e):
            manageView.operations.append(ManageJob(intent_id: e.intent_id, kind: "thread_create", state: "succeeded", workspace_id: e.workspace_id, thread_id: "created-thread"))
            setOperation(e.intent_id, "succeeded")
        case .workspace_close(let e):
            manageView.operations.append(ManageJob(intent_id: e.intent_id, kind: "workspace_close", state: "failed", workspace_id: e.workspace_id,
                busy: ManageBusy(pending_turns: 2, running_tasks: 1), error: LocalError(code: "workspace_busy", message: "Busy")))
            setOperation(e.intent_id, "failed", LocalError(code: "workspace_busy", message: "Busy"))
        case .workspace_identity(let e):
            manageView.operations.append(ManageJob(intent_id: e.intent_id, kind: "workspace_identity", state: "succeeded", workspace_id: e.workspace_id))
            setOperation(e.intent_id, "succeeded")
        case .history_search(let e): setOperation(e.intent_id, "succeeded")
        case .composer_select(let e):
            if holdSelection { heldSelection = e; setOperation(e.intent_id, "pending") }
            else { try saveSelection(e) }
        case .draft_attachment_chunk(let e):
            if rejectChunks && !e.data_base64.isEmpty { throw CoreBridgeError.status(5) }
        case .draft_set(let e):
            if rejectDraft { setOperation(e.intent_id, "failed", LocalError(code: "resource_limit", message: "Draft is too large.")); break }
            var view = try draftView ?? JSONDecoder().decode(ComposerQuery.self, from: SharedFixtures.data("d06", "composer-idle.json")).data!
            view.draft = ChatDraft(revision: e.intent_id, text: e.text, attachments: e.attachments.map { ChatAttachment(local_id: $0.local_id, name: $0.name, mime: $0.mime, byte_size: $0.byte_size) }, persisted: true)
            draftView = view
            setOperation(e.intent_id, "succeeded")
        case .composer_reply(let e):
            var view = try draftView ?? JSONDecoder().decode(ComposerQuery.self, from: SharedFixtures.data("d06", "composer-idle.json")).data!
            if !canReply { setOperation(e.intent_id, "failed", LocalError(code: "unsupported", message: "Replies aren't available.")); break }
            reply = e.message_id.isEmpty ? nil : ChatReply(message_id: e.message_id, quote: e.quote, author: e.author)
            draftView = view
            setOperation(e.intent_id, "succeeded")
        case .send(let e):
            if e.draft_revision == draftView?.draft.revision {
                draftView?.draft.text = ""
                draftView?.send_operation = CoreOperation(intent_id: e.intent_id, state: "pending", error: nil)
                setOperation(e.intent_id, "pending")
            } else { setOperation(e.intent_id, "failed", LocalError(code: "draft_unavailable", message: "Stale draft.")) }
        case .skill_open(let e):
            if let code = _skillCode {
                openedSkill = nil
                setOperation(e.intent_id, "failed", LocalError(code: code, message: ""))
            } else {
                openedSkill = OpenedSkill(workspace_id: e.workspace_id, thread_id: e.thread_id, tool_call_id: e.tool_call_id,
                                          name: e.name, status: "ready", content: _skillText)
                setOperation(e.intent_id, "succeeded")
            }
        case .skill_close: openedSkill = nil
        case .companion_transcript_save(let e):
            if _refuseSaves > 0 {
                _refuseSaves -= 1
                setOperation(e.intent_id, "failed", LocalError(code: "offline", message: ""))
            } else { setOperation(e.intent_id, "succeeded") }
        case .approval_decide(let e):
            if let onDecide = _onDecide { onDecide(self, e.intent_id) }
            else { _thread = "approval-pending"; setOperation(e.intent_id, "pending") }
        case .approval_text(let e):
            approvalTextRead = _approvalText != nil
            setOperation(e.intent_id, approvalTextRead ? "succeeded" : "failed", approvalTextRead ? nil : LocalError(code: "stale_approval", message: ""))
        default: break
        }
        // Like the real core: `hosts`/`operations` are announced only when they changed.
        var scopes = changed(["home", "workspaces", "manage"], to: "\(row.phase)")
        if try Self.stable(row) != hostBefore { scopes.append("hosts") }
        if operationsChanged { scopes.append("operations"); operationsChanged = false }
        if _ensured {
            scopes += changed([chatSelector("thread", chatWS, chatThread)], to: "\(_thread) \(_turnStatus ?? "") \(threadEdits) \(approvalTextRead)")
            let draft = draftView.map { "\($0.draft.revision) \($0.draft.text.isEmpty) \($0.selection) \($0.send_operation?.state ?? "")" } ?? ""
            scopes += changed([chatSelector("composer", chatWS, chatThread)], to: "\(_composer) \(draft) \(reply?.message_id ?? "")")
        }
        effects.append(.state_changed(EffectStateChanged(effect_id: next(), generation: "1", revision: String(sequence), scopes: scopes)))
        return try encoded(EffectBatch(api_version: 1, revision: String(sequence), effects: effects))
    }

    /// Encoded with a fixed key order, so equal values give equal bytes.
    private static func stable(_ row: HostView) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(row)
    }

    /// `selectors`, or none when they were already announced at `version`.
    private func changed(_ selectors: [String], to version: String) -> [String] {
        guard announcesChangesOnly else { return selectors }
        defer { announced[selectors[0]] = version }
        return announced[selectors[0]] == version ? [] : selectors
    }

    private static let notFound = Data(#"{"api_version":1,"revision":"1","data":null,"error":{"domain":"input","code":"not_found","message":"Unknown thread."}}"#.utf8)

    func query(_ selector: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        switch selector {
        case "hosts":
            return try encoded(HostsQuery(api_version: 1, revision: String(sequence),
                                          data: HostsView(items: [row], operations: order.compactMap { _operations[$0] }), error: nil))
        case "operations":
            return try encoded(OperationsQuery(api_version: 1, revision: String(sequence),
                                               data: OperationsView(items: order.compactMap { _operations[$0] }), error: nil))
        case "manage": return try encoded(ManageQuery(api_version: 1, revision: String(sequence), data: manageView, error: nil))
        case "home": return try encoded(K09.homeLive)
        case "workspaces": return try encoded(K09.workspacesLive)
        case "opened_skill":
            return try encoded(OpenedSkillQuery(api_version: 1, revision: String(sequence), data: OpenedSkillView(skill: openedSkill), error: nil))
        case "companion_skills":
            guard let view = _companionSkills else { return Self.notFound }
            return try encoded(CompanionSkillsQuery(api_version: 1, revision: String(sequence), data: view, error: nil))
        case "companion_files":
            guard let view = _companionFiles else { return Self.notFound }
            return try encoded(CompanionFilesQuery(api_version: 1, revision: String(sequence), data: view, error: nil))
        default:
            // The rows of a running reply alone, as the real core sends them: the app keeps the saved rows
            // it already has (`ThreadViewCache`).
            if announcesChangesOnly, selector.hasPrefix("thread_live:") {
                guard _ensured, var thread = try JSONDecoder().decode(ThreadQuery.self, from: SharedFixtures.data(directory, "\(_thread).json")).data else { return Self.notFound }
                let saved = thread.rows.count + _extraRows.prefix { $0.delivery != "streaming" }.count
                thread.rows = Array((thread.rows + _extraRows).dropFirst(saved))
                if let status = _turnStatus { thread.turn = ChatTurn(turn_id: "fixture-turn", status: status) }
                let bytes = try encoded(ThreadQuery(api_version: 1, revision: String(sequence), data: thread, error: nil))
                guard var object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any], var view = object["data"] as? [String: Any] else { return bytes }
                view["live_from"] = saved
                view["prefix_digest"] = "\(_thread) \(saved)"
                object["data"] = view
                return try JSONSerialization.data(withJSONObject: object)
            }
            if selector.hasPrefix("thread:") {
                guard _ensured else { return Self.notFound }
                let recorded = SharedFixtures.data(directory, "\(_thread).json")
                guard !_extraRows.isEmpty || approvalTextRead || _turnStatus != nil, var thread = try JSONDecoder().decode(ThreadQuery.self, from: recorded).data else { return recorded }
                thread.rows += _extraRows
                if approvalTextRead { thread.approval?.real = _approvalText }
                if let status = _turnStatus { thread.turn = ChatTurn(turn_id: "fixture-turn", status: status) }
                return try encoded(ThreadQuery(api_version: 1, revision: String(sequence), data: thread, error: nil))
            }
            if selector.hasPrefix("composer:") {
                if var view = draftView {
                    view.can_reply = canReply; view.reply = reply
                    return try encoded(ComposerQuery(api_version: 1, revision: String(sequence), data: view, error: nil))
                }
                guard _ensured && directory == "d06" else { return Self.notFound }
                let recorded = SharedFixtures.data("d06", "\(_composer).json")
                guard canReply, var view = try JSONDecoder().decode(ComposerQuery.self, from: recorded).data else { return recorded }
                view.can_reply = true; view.reply = reply
                return try encoded(ComposerQuery(api_version: 1, revision: String(sequence), data: view, error: nil))
            }
            if selector.hasPrefix("{") { return utility(selector) }
            return Self.notFound
        }
    }

    private func utility(_ selector: String) -> Data {
        _utilityQueries += 1
        let query = (try? JSONSerialization.jsonObject(with: Data(selector.utf8))) as? [String: Any] ?? [:]
        let kind = query["utility"] as? String ?? "", text = query["text"] as? String ?? ""
        if directory == "d06", let recorded = RecordedRenders.result(kind, text, language: query["language"] as? String) { return recorded }
        if kind == "markdown", let nodes = _markdownNodes[text],
           let data = try? JSONEncoder().encode(MarkdownQuery(api_version: 1, revision: "1", data: MarkdownView(nodes: nodes))) {
            return data
        }
        _fallbackRenders += 1
        let bytes = text.utf8.count
        let data: Any
        switch kind {
        case "markdown":
            let leaf: [String: Any] = ["kind": "text", "start": 0, "end": bytes, "text": text, "children": []]
            let paragraph: [String: Any] = ["kind": "paragraph", "start": 0, "end": bytes, "children": [leaf]]
            data = ["nodes": [["kind": "document", "start": 0, "end": bytes, "children": [paragraph]]]]
        case "highlight": data = ["spans": []]
        default: data = ["files": []]
        }
        return (try? JSONSerialization.data(withJSONObject: ["api_version": 1, "revision": "1", "data": data])) ?? Data()
    }

    func close() {}
}

/// One saved host backed by a `ChatCore`, as the app wires it.
@MainActor
final class ChatHarness {
    let storage = MemoryStorage()
    private(set) var hosts: HostsModel!
    private(set) var browse: BrowseModel!
    private(set) var cores: [ChatCore] = []
    private var networkIDs = 1
    var core: ChatCore { cores.last! }

    func launch(network: Bool = true, setup: @escaping (ChatCore) -> Void = { _ in },
                make: @escaping (SavedHost) -> ChatCore = { ChatCore($0) }) async throws {
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Studio")], active: "alpha")))
        let storage = self.storage
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { [unowned self] saved, store in
            let fake = make(saved)
            setup(fake)
            self.cores.append(fake)
            return CoreHost(core: fake, store: store, transport: NullTransport(),
                            storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        self.hosts = hosts
        browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: network, id: network ? "net-1" : ""))
        hosts.begin()
        try await waitUntil("host row") { browse.state.host != nil }
        if network { try await waitUntil("ready") { browse.state.host?.phase == "ready" } }
    }

    func setNetwork(_ available: Bool) {
        networkIDs += 1
        hosts.network(NetworkState(available: available, id: available ? "net-\(networkIDs)" : ""))
    }

    /// Delivers whatever the fake core now holds, like a tail response landing.
    func deliver(_ change: (ChatCore) -> Void = { _ in }) {
        change(core)
        setNetwork(true)
    }

    func close() async {
        await hosts?.close()
        FocusClaim.owner = nil
    }
}
