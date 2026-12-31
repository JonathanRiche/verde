import Foundation

/*
 * `CompanionRPC` over the host core. Each call sends one intent, follows its receipt in
 * `operations`, then answers from the `companion` view in the shape `CompanionClient` expects. The
 * core keeps that view current from the daemon's `companions` topic, so `CompanionModel` also reads
 * it directly for live updates. Companion content is never logged.
 *
 * The intents and the view follow the "client_core API" section of the Companions v2 contract:
 * `companion_refresh/create/update/delete/set_active`, `companion_crew_refresh` and
 * `companion_brain_switch` over `vc_host_handle`, answered from the `companion` selector. The R2 panels
 * (`companion_activity`, `companion_files`, `companion_memory`, `companion_skills`, `companion_needs_you`, `companion_crew_index`) are read by
 * `CompanionModel` from their own selectors after the matching `*_refresh` event. Intent
 * tags live in `CompanionIntent`, the view's shape in `CompanionViewState`.
 */

/// The `companion` view as this build reads it: the companion list (contract §4 `companion.list`)
/// plus the active companion's crew and the latest brain switch.
struct CompanionViewState: Decodable {
    struct Crew: Decodable {
        var workspace_id = ""
        var thread_id = ""
        var links: [CrewLink] = []
        var summary = CompanionCrewSummary()
        var loading = false
        var loaded = false
        var error: LocalError?
        private enum Keys: String, CodingKey { case workspace_id, thread_id, links, summary, loading, loaded, error }
        init(workspace_id: String = "", thread_id: String = "", links: [CrewLink] = [],
             summary: CompanionCrewSummary = CompanionCrewSummary(),
             loading: Bool = false, loaded: Bool = false, error: LocalError? = nil) {
            self.workspace_id = workspace_id
            self.thread_id = thread_id
            self.links = links
            self.summary = summary
            self.loading = loading
            self.loaded = loaded
            self.error = error
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            workspace_id = try c.decodeIfPresent(String.self, forKey: .workspace_id) ?? ""
            thread_id = try c.decodeIfPresent(String.self, forKey: .thread_id) ?? ""
            links = try c.decodeIfPresent([CrewLink].self, forKey: .links) ?? []
            summary = try c.decodeIfPresent(CompanionCrewSummary.self, forKey: .summary) ?? CompanionCrewSummary()
            loading = try c.decodeIfPresent(Bool.self, forKey: .loading) ?? false
            loaded = try c.decodeIfPresent(Bool.self, forKey: .loaded) ?? false
            error = try c.decodeIfPresent(LocalError.self, forKey: .error)
        }
    }

    var loaded = false
    var loading = false
    var saving = false
    var supported = true
    var list = CompanionList()
    var crew = Crew()
    var brain_switch: BrainSwitchState?
    /// The companion a `companion_create` intent made (`intent_id` → `companion_id`).
    var last_created: (intent: String, id: String)?
    var errorCode: String?
    /// False while offline and for a device that may only read.
    var can_edit = false

    private enum Keys: String, CodingKey { case loaded, loading, saving, supported, can_edit, crew, brain_switch, last_created, error }
    private struct Created: Decodable { var intent_id: String?; var companion_id: String? }
    private struct ErrorCode: Decodable { var code: String? }
    init(loaded: Bool = false, loading: Bool = false, saving: Bool = false, supported: Bool = true,
         list: CompanionList = CompanionList(), crew: Crew = Crew(), brain_switch: BrainSwitchState? = nil,
         last_created: (intent: String, id: String)? = nil, errorCode: String? = nil) {
        self.loaded = loaded
        self.loading = loading
        self.saving = saving
        self.supported = supported
        self.list = list
        self.crew = crew
        self.brain_switch = brain_switch
        self.last_created = last_created
        self.errorCode = errorCode
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        loaded = try c.decodeIfPresent(Bool.self, forKey: .loaded) ?? false
        loading = try c.decodeIfPresent(Bool.self, forKey: .loading) ?? false
        saving = try c.decodeIfPresent(Bool.self, forKey: .saving) ?? false
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? true
        can_edit = try c.decodeIfPresent(Bool.self, forKey: .can_edit) ?? false
        // `revision`, `active_id` and `companions` sit at the top level of the view.
        list = (try? CompanionList(from: decoder)) ?? CompanionList()
        crew = (try? c.decodeIfPresent(Crew.self, forKey: .crew)) ?? Crew()
        brain_switch = try? c.decodeIfPresent(BrainSwitchState.self, forKey: .brain_switch)
        if let created = try? c.decodeIfPresent(Created.self, forKey: .last_created), let intent = created.intent_id, let id = created.companion_id {
            last_created = (intent, id)
        }
        errorCode = (try? c.decodeIfPresent(ErrorCode.self, forKey: .error))?.code
    }
}

private struct CompanionViewQuery: Decodable { var data: CompanionViewState? }

func decodeCompanionView(_ data: Data?) -> CompanionViewState? {
    guard let data else { return nil }
    return (try? JSONDecoder().decode(CompanionViewQuery.self, from: data))?.data
}

private struct CrewParams: Decodable {
    var workspace_id: String
    var parent_thread_id: String
    var fresh: Bool?
}
private struct BrainParams: Decodable {
    var companion_id: String?
    var provider: String
    var model: String?
    var brief: Bool?
}
private struct ListReply: Encodable {
    var revision: Int64
    var active_id: String
    var companions: [CompanionWire]
}
private struct MutationReply: Encodable {
    var revision: Int64
    var companion: CompanionWire?
    var active_id: String?
}
private struct LinksReply: Encodable { var links: [CrewLink] }
private struct BrainReply: Encodable { var brain_switch: BrainSwitchState? }

/// `CompanionRow` back on the wire (contract §4 `Companion` JSON).
struct CompanionWire: Encodable {
    let entry: CompanionRow
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyCodingKey.self)
        try c.encode(entry.id, forKey: AnyCodingKey("id"))
        try c.encode(entry.name, forKey: AnyCodingKey("name"))
        try c.encode(entry.lookRaw, forKey: AnyCodingKey("look"))
        try c.encode(entry.shapeRaw, forKey: AnyCodingKey("shape"))
        try c.encode(entry.colorRaw, forKey: AnyCodingKey("color"))
        try c.encode(entry.scopeRaw, forKey: AnyCodingKey("scope"))
        try c.encode(entry.scope_workspace_ids, forKey: AnyCodingKey("scope_workspace_ids"))
        try c.encode(entry.autonomyRaw, forKey: AnyCodingKey("autonomy"))
        try c.encode(entry.provider, forKey: AnyCodingKey("provider"))
        try c.encode(entry.model, forKey: AnyCodingKey("model"))
        try c.encode(entry.thread_id, forKey: AnyCodingKey("thread_id"))
        if !entry.workspace_id.isEmpty { try c.encode(entry.workspace_id, forKey: AnyCodingKey("workspace_id")) }
        try c.encode(entry.orders, forKey: AnyCodingKey("orders"))
        try c.encode(entry.sort_index, forKey: AnyCodingKey("sort_index"))
        try c.encode(entry.created_at_ms, forKey: AnyCodingKey("created_at_ms"))
        try c.encode(entry.updated_at_ms, forKey: AnyCodingKey("updated_at_ms"))
    }
}

extension CrewLink: Encodable {
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyCodingKey.self)
        try c.encodeIfPresent(host, forKey: AnyCodingKey("host"))
        try c.encodeIfPresent(turn_id, forKey: AnyCodingKey("turn_id"))
        try c.encode(link_id, forKey: AnyCodingKey("link_id"))
        try c.encode(workspace_id, forKey: AnyCodingKey("workspace_id"))
        try c.encode(parent_workspace_id, forKey: AnyCodingKey("parent_workspace_id"))
        try c.encode(local_thread_id, forKey: AnyCodingKey("local_thread_id"))
        try c.encode(title, forKey: AnyCodingKey("title"))
        try c.encode(provider, forKey: AnyCodingKey("provider"))
        try c.encode(status, forKey: AnyCodingKey("status"))
        try c.encode(status_label, forKey: AnyCodingKey("status_label"))
        try c.encode(needs_you, forKey: AnyCodingKey("needs_you"))
        try c.encode(summary, forKey: AnyCodingKey("summary"))
        try c.encode(started_at_ms, forKey: AnyCodingKey("started_at_ms"))
        try c.encode(updated_at_ms, forKey: AnyCodingKey("updated_at_ms"))
        try c.encode(hidden, forKey: AnyCodingKey("hidden"))
    }
}

struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ value: String) { stringValue = value }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// The core intents behind each companion call: raw tagged events (type + fields). Create, update,
/// delete and set-active params arrive as the daemon's JSON object (contract §4) and are forwarded
/// field for field; the core's events use the same names and types.
enum CompanionIntent {
    static func tag(_ method: CompanionMethod) -> String {
        switch method {
        case .list: return "companion_refresh"
        case .create: return "companion_create"
        case .update: return "companion_update"
        case .delete: return "companion_delete"
        case .setActive: return "companion_set_active"
        case .newConversation: return "companion_new_conversation"
        case .ask: return "companion_ask"
        case .activityRefresh: return "companion_activity_refresh"
        case .memoryRefresh: return "companion_memory_refresh"
        case .needsYouRefresh: return "companion_needs_you_refresh"
        case .crewIndexRefresh: return "companion_crew_index_refresh"
        case .memoryWrite: return "companion_memory_write"
        case .memoryUndo: return "companion_memory_undo"
        case .skillsRefresh: return "companion_skills_refresh"
        case .skillOpen: return "companion_skill_open"
        case .skillWrite: return "companion_skill_write"
        case .skillRemove: return "companion_skill_remove"
        case .filesRefresh: return "companion_files_refresh"
        case .filesMore: return "companion_files_more"
        case .routineResolve: return "companion_routine_resolve"
        case .accessResolve: return "companion_access_resolve"
        case .selfChangeResolve: return "companion_self_change_resolve"
        case .decisionUpdate: return "companion_decision_update"
        case .linksList: return "companion_crew_refresh"
        case .brainSwitch: return "companion_brain_switch"
        case .ruleList: return "companion_rules_load"
        case .ruleUpsert: return "companion_rule_upsert"
        case .ruleDelete: return "companion_rule_delete"
        case .commitmentList: return "companion_commitments_load"
        case .commitmentUpdate: return "companion_commitment_update"
        case .changeLoad: return "companion_change_load"
        case .delegationList: return "companion_delegations"
        case .delegationUpsert: return "companion_delegation_upsert"
        case .delegationDelete: return "companion_delegation_delete"
        case .decisionAudit: return "companion_decision_audit"
        }
    }

    /// The intent for `method` with the daemon-shaped `params` (a JSON object).
    static func make(_ method: CompanionMethod, intentID: String, params: Data) throws -> (String, [String: JSONValue]) {
        var fields: [String: JSONValue] = ["intent_id": .string(intentID)]
        switch method {
        case .list:
            break
        case .create, .update, .delete, .setActive, .newConversation, .ask, .activityRefresh, .memoryRefresh, .needsYouRefresh,
             .crewIndexRefresh, .memoryWrite, .memoryUndo, .routineResolve, .accessResolve, .selfChangeResolve, .decisionUpdate,
             .skillsRefresh, .skillOpen, .skillWrite, .skillRemove, .filesRefresh, .filesMore,
             .ruleList, .ruleUpsert, .ruleDelete, .commitmentList, .commitmentUpdate, .changeLoad,
             .delegationList, .delegationUpsert, .delegationDelete, .decisionAudit:
            guard case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: params) else { throw CompanionRPCError.invalidResponse }
            for (key, value) in object where key != "intent_id" { fields[key] = value }
        case .linksList:
            guard let request = try? JSONDecoder().decode(CrewParams.self, from: params) else { throw CompanionRPCError.invalidResponse }
            fields["workspace_id"] = .string(request.workspace_id)
            fields["thread_id"] = .string(request.parent_thread_id)
            fields["fresh"] = .bool(request.fresh ?? false)
        case .brainSwitch:
            guard let request = try? JSONDecoder().decode(BrainParams.self, from: params) else { throw CompanionRPCError.invalidResponse }
            fields["provider"] = .string(request.provider)
            fields["brief"] = .bool(request.brief ?? true)
            if let id = request.companion_id, !id.isEmpty { fields["companion_id"] = .string(id) }
            if let model = request.model, !model.isEmpty { fields["model"] = .string(model) }
        }
        return (tag(method), fields)
    }
}

/// Daemon/core codes meaning "this host has no v2 companions".
private let unsupportedCodes: Set<String> = ["method_not_found", "unknown_method", "scope_denied", "unsupported"]

/// What a settled call was about, for picking its answer out of the view.
struct CompanionCallContext {
    var crew: (workspace: String, thread: String)?
    var intent: String?
    /// `companion.update/delete/set_active/new_conversation`.
    var id: String?
    /// `companion.create`: the cleaned name, to find the new row.
    var name: String?
}

/// Maps one settled companion intent and the `companion` view onto a `CompanionRPC` reply.
func companionReply(_ method: CompanionMethod, operation: CoreOperation, view: CompanionViewState?,
                    context: CompanionCallContext = CompanionCallContext()) throws -> Data {
    if operation.state == "failed" || operation.state == "uncertain" {
        let code = operation.error?.rpc_code ?? operation.error?.code ?? "failed"
        if unsupportedCodes.contains(code) || view?.supported == false { throw CompanionRPCError.unsupported }
        if code == "stale_revision" || code == "conflict" { throw CompanionRPCError.conflict }
        throw CompanionRPCError.remote(code: code)
    }
    guard let view else { throw CompanionRPCError.invalidResponse }
    if !view.supported { throw CompanionRPCError.unsupported }
    let list = view.list
    let encoder = JSONEncoder()
    switch method {
    case .list:
        guard view.loaded else { throw CompanionRPCError.remote(code: view.errorCode ?? "not_loaded") }
        return try encoder.encode(ListReply(revision: list.revision, active_id: list.active_id, companions: list.companions.map { CompanionWire(entry: $0) }))
    case .create:
        let createdID = view.last_created.flatMap { $0.intent == context.intent ? $0.id : nil }
        let made = list.companions.first { $0.id == createdID }
            ?? list.companions.first { $0.name.caseInsensitiveCompare(context.name ?? "") == .orderedSame }
        return try encoder.encode(MutationReply(revision: list.revision, companion: made.map { CompanionWire(entry: $0) }))
    case .update, .newConversation:
        let row = list.companions.first { $0.id == context.id }
        return try encoder.encode(MutationReply(revision: list.revision, companion: row.map { CompanionWire(entry: $0) }))
    case .delete, .ask, .activityRefresh, .memoryRefresh, .needsYouRefresh, .crewIndexRefresh, .memoryWrite,
         .memoryUndo, .skillsRefresh, .skillOpen, .skillWrite, .skillRemove, .filesRefresh, .filesMore,
         .routineResolve, .accessResolve, .selfChangeResolve, .decisionUpdate, .ruleList, .ruleUpsert,
         .ruleDelete, .commitmentList, .commitmentUpdate, .changeLoad,
         .delegationList, .delegationUpsert, .delegationDelete, .decisionAudit:
        // R2 panels and R9 rules/commitments answer through their own selectors; the receipt is the answer here.
        return try encoder.encode(MutationReply(revision: list.revision))
    case .setActive:
        return try encoder.encode(MutationReply(revision: list.revision, active_id: list.active_id))
    case .linksList:
        let matches = context.crew.map { view.crew.workspace_id == $0.workspace && view.crew.thread_id == $0.thread } ?? true
        guard matches, view.crew.loaded, !view.crew.loading, view.crew.error == nil else { throw CompanionRPCError.remote(code: "status_unavailable") }
        return try encoder.encode(LinksReply(links: view.crew.links))
    case .brainSwitch:
        let state = view.brain_switch.flatMap { context.intent == nil || $0.intent_id == context.intent ? $0 : nil }
        if let state, state.status == "failed" { throw CompanionRPCError.remote(code: state.error_code ?? "failed") }
        return try encoder.encode(BrainReply(brain_switch: state))
    }
}

/// Whether the view is still finishing work that a just-settled receipt may have coalesced into.
func companionBusy(_ method: CompanionMethod, _ view: CompanionViewState) -> Bool {
    switch method {
    case .list: return view.loading
    case .create, .update, .delete, .setActive, .newConversation: return view.saving
    case .ask, .activityRefresh, .memoryRefresh, .needsYouRefresh, .crewIndexRefresh, .memoryWrite, .memoryUndo,
         .skillsRefresh, .skillOpen, .skillWrite, .skillRemove, .filesRefresh, .filesMore,
         .routineResolve, .accessResolve, .selfChangeResolve, .decisionUpdate, .ruleList, .ruleUpsert, .ruleDelete,
         .commitmentList, .commitmentUpdate, .changeLoad,
         .delegationList, .delegationUpsert, .delegationDelete, .decisionAudit: return false
    case .linksList: return view.crew.loading
    case .brainSwitch: return false
    }
}

private struct IDParam: Decodable { var id: String?; var name: String? }

final class CoreCompanionRPC: CompanionRPC {
    static let timeout: Duration = .seconds(20)
    static let step: Duration = .milliseconds(100)
    private let session: PairingModel

    init(session: PairingModel) { self.session = session }

    func call(_ method: CompanionMethod, params: Data) async throws -> Data {
        await session.start()
        guard let host = await session.host else { throw CompanionRPCError.remote(code: "offline") }
        let intent = UUID().uuidString
        var context = CompanionCallContext(intent: intent)
        if method == .linksList, let request = try? JSONDecoder().decode(CrewParams.self, from: params) {
            context.crew = (request.workspace_id, request.parent_thread_id)
        }
        if let ids = try? JSONDecoder().decode(IDParam.self, from: params) {
            context.id = ids.id
            context.name = ids.name.map(cleanCompanionName)
        }
        let event = try CompanionIntent.make(method, intentID: intent, params: params)
        do { try await host.sendIntent(event.0, event.1) }
        // An older core rejects tags it doesn't know: that host has no v2 companions yet.
        catch CoreBridgeError.rejected { throw method == .list ? CompanionRPCError.unsupported : CompanionRPCError.remote(code: "rejected") }
        catch { throw CompanionRPCError.remote(code: "unavailable") }

        let deadline = ContinuousClock.now.advanced(by: Self.timeout)
        var operation: CoreOperation?
        repeat {
            let (seq, storeOp, storeComp) = await MainActor.run {
                (session.store.currentApplySeq,
                 session.store.operations?.data?.items.first { $0.intent_id == intent },
                 decodeCompanionView(session.store.snapshots["companion"]))
            }
            if let storeOp {
                operation = storeOp
            } else if operation == nil || operation?.state == "pending" {
                let data = try? await host.query("operations")
                operation = data.flatMap { try? JSONDecoder().decode(OperationsQuery.self, from: $0) }?
                    .data?.items.first { $0.intent_id == intent }
            }
            let view: CompanionViewState?
            if let storeComp {
                view = storeComp
            } else {
                view = decodeCompanionView(try? await host.query("companion"))
            }
            // A brain switch answers as soon as the view shows it under way (the brief can take a while).
            if method == .brainSwitch, let state = view?.brain_switch, state.intent_id == intent, state.status != "pending" {
                return try companionReply(method, operation: operation ?? CoreOperation(intent_id: intent, state: "succeeded", error: nil),
                                          view: view, context: context)
            }
            if let operation, operation.state != "pending" {
                if operation.state != "succeeded" || view.map({ !companionBusy(method, $0) }) ?? true {
                    return try companionReply(method, operation: operation, view: view, context: context)
                }
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            let cap = remaining < .milliseconds(250) ? remaining : .milliseconds(250)
            let store = session.store
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await store.waitForNextApply(after: seq) }
                group.addTask { try? await Task.sleep(for: cap) }
                _ = await group.next()
                group.cancelAll()
            }
            try Task.checkCancellation()
        } while ContinuousClock.now < deadline
        throw CompanionRPCError.remote(code: "timeout")
    }
}
