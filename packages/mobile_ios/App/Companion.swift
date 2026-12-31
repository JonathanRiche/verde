import Foundation

/*
 * Companions v2: wire models, enums and crew mapping. Pure and unit tested; `CompanionModel` owns
 * the effects. The daemon stores companions as rows (`companion.list/create/update/delete/
 * set_active`, contract §4) and appends a companion's persona and standing orders to every turn in
 * its thread, so the app sends ordinary chat turns. Names, orders and summaries are user content and
 * are never logged.
 */

// MARK: - Enums (contract §3, exact strings, in this order)

// `CompanionLook`, `CompanionShape`, `CompanionScope`, `CompanionAutonomy` and `CompanionKeyRole`
// are the core's generated enums (CoreModels.swift); these extensions add the app's labels and
// lenient wire reads.

/// The visual model. Cubby is first and the default; an unknown look from a newer peer draws as Cubby.
extension CompanionLook: CaseIterable, Identifiable {
    static var allCases: [CompanionLook] { [.cubby, .sprout, .moss, .wren, .cap, .bloom, .bolt, .leo, .pup] }
    var id: String { rawValue }
    var label: String {
        switch self {
        case .cubby: return "Cubby"
        case .sprout: return "Sprout"
        case .moss: return "Moss"
        case .wren: return "Wren"
        case .cap: return "Cap"
        case .bloom: return "Bloom"
        case .bolt: return "Bolt"
        case .leo: return "Leo"
        case .pup: return "Pup"
        }
    }
}

/// The wire name `house` is labelled Pentagon.
extension CompanionShape: CaseIterable, Identifiable {
    static var allCases: [CompanionShape] {
        [.cube, .circle, .blob, .square, .sparkle, .clover, .heart, .flower, .drop, .pill, .triangle, .house, .cog, .hexagon]
    }
    var id: String { rawValue }
    var label: String { self == .house ? "Pentagon" : rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// The 12 swatches of the Color tab, in order.
let companionColorSwatches = ["#f4f4f4", "#8b5a2b", "#ff3b3b", "#ff6a00", "#ff9f0a", "#ffd60a",
                              "#00c46a", "#00b8a9", "#0a84ff", "#8e5cf7", "#ff3ea5", "#8e8e93"]

/// Spoken names for the swatches (VoiceOver).
func companionSwatchName(_ hex: String) -> String {
    switch hex {
    case "#f4f4f4": return "White"
    case "#8b5a2b": return "Brown"
    case "#ff3b3b": return "Red"
    case "#ff6a00": return "Orange"
    case "#ff9f0a": return "Amber"
    case "#ffd60a": return "Yellow"
    case "#00c46a": return "Green"
    case "#00b8a9": return "Teal"
    case "#0a84ff": return "Blue"
    case "#8e5cf7": return "Purple"
    case "#ff3ea5": return "Pink"
    case "#8e8e93": return "Grey"
    default: return hex
    }
}

extension CompanionAutonomy: CaseIterable, Identifiable {
    static var allCases: [CompanionAutonomy] { [.careful, .steady, .autonomous] }
    var id: String { rawValue }
    init(wire: String) { self = CompanionAutonomy(rawValue: wire) ?? .steady }
    var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var detail: String {
        switch self {
        case .careful: return "Asks before commands and routines"
        case .steady: return "Reads and drafts freely; asks before commands"
        case .autonomous: return "A reviewer approves routine work"
        }
    }
}

/// Global companion appearance preferences (contract §5), stored locally.
enum CompanionLookPrefs {
    static let matchThemeKey = "companions.match_theme_colors"
    static let reduceMotionKey = "companions.reduce_motion"
    /// "Show Companions shortcuts": the workspace-list row and Home's create card (on by default).
    static let showEntryPointsKey = "companions.show_companion_entry_points"
    static let showEntryPointsDefault = true
    /// R3/R4 "Show workspace scope in companion header": restores the "↔ All workspaces" pill (default off).
    static let headerScopeKey = "companions.companion_header_details"
}

// MARK: - Companion rows

/// Decodes an integer sent as a number or a decimal string (the core's views use strings).
private func flexibleInt<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Int64? {
    if let value = try? c.decodeIfPresent(Int64.self, forKey: key) { return value }
    if let value = try? c.decodeIfPresent(String.self, forKey: key) { return Int64(value) }
    return nil
}

/// One companion row (contract §4 `Companion`). Enum fields keep their wire string so a value from
/// a newer peer survives and only renders as the default.
struct CompanionRow: Decodable, Identifiable, Equatable {
    static let nameLimit = 32
    static let ordersLimit = 1024

    var id: String
    var name: String
    var lookRaw = "cubby"
    var shapeRaw = "cube"
    var colorRaw = "auto"
    var scopeRaw = "all"
    var scope_workspace_ids: [String] = []
    var autonomyRaw = "steady"
    var provider = ""
    var model = ""
    /// The companion's conversation, created by the daemon with the companion.
    var thread_id = ""
    /// The thread's workspace (the Companions workspace) when the host reports it.
    var workspace_id = ""
    var orders = ""
    var sort_index: Int64 = 0
    var created_at_ms: Int64 = 0
    var updated_at_ms: Int64 = 0
    /// R2: the lead companion (★); at most one. `leadKnown` is false on hosts that don't send it.
    var lead = false
    var leadKnown = false
    /// R2: the companion's needs-you cards (approvals, crew, proposals, requests); nil when not sent.
    var needs_you: Int?
    /// Open questions for the user that `needs_you` leaves out; nil when not sent.
    var questions_open: Int?
    /// R2: "may create routines freely" (proposed routines start enabled).
    var routines_freely = false
    /// R3: reasoning effort and speed (fast mode); "" is the harness default.
    var effort = ""
    var speed = ""
    /// R5: "pending" while the companion's first-run onboarding runs, then "done" ("" from older hosts).
    var setup_state = ""
    var setupPending: Bool { setup_state == "pending" }

    var look: CompanionLook { CompanionLook(wire: lookRaw) }
    var shape: CubbyShape { CubbyShape(wire: shapeRaw) }
    var color: CompanionColorChoice { CompanionColorChoice(wire: colorRaw) }
    var autonomy: CompanionAutonomy { CompanionAutonomy(wire: autonomyRaw) }
    /// Unknown scopes are treated as `all` (the default).
    var scope: CompanionScope { CompanionScope(rawValue: scopeRaw) ?? .all }
    var appearance: CompanionAppearance { CompanionAppearance(look: look, shape: shape, color: color) }

    init(id: String, name: String, appearance: CompanionAppearance = CompanionAppearance(), autonomy: CompanionAutonomy = .steady,
         thread_id: String = "", provider: String = "", model: String = "", orders: String = "", sort_index: Int64 = 0) {
        self.id = id
        self.name = name
        lookRaw = appearance.look.rawValue
        shapeRaw = appearance.shape.rawValue
        colorRaw = appearance.color.wire
        autonomyRaw = autonomy.rawValue
        self.thread_id = thread_id
        self.provider = provider
        self.model = model
        self.orders = orders
        self.sort_index = sort_index
    }

    private enum Keys: String, CodingKey {
        case id, name, look, shape, color, scope, scope_workspace_ids, autonomy, provider, model, thread_id, workspace_id, orders
        case sort_index, created_at_ms, updated_at_ms, lead, needs_you, questions_open, routines_freely, effort, speed, setup_state
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        lookRaw = (try? c.decodeIfPresent(String.self, forKey: .look)) ?? "cubby"
        shapeRaw = (try? c.decodeIfPresent(String.self, forKey: .shape)) ?? "cube"
        colorRaw = (try? c.decodeIfPresent(String.self, forKey: .color)) ?? "auto"
        scopeRaw = (try? c.decodeIfPresent(String.self, forKey: .scope)) ?? "all"
        scope_workspace_ids = (try? c.decodeIfPresent([String].self, forKey: .scope_workspace_ids)) ?? []
        autonomyRaw = (try? c.decodeIfPresent(String.self, forKey: .autonomy)) ?? "steady"
        provider = (try? c.decodeIfPresent(String.self, forKey: .provider)) ?? ""
        model = (try? c.decodeIfPresent(String.self, forKey: .model)) ?? ""
        thread_id = (try? c.decodeIfPresent(String.self, forKey: .thread_id)) ?? ""
        workspace_id = (try? c.decodeIfPresent(String.self, forKey: .workspace_id)) ?? ""
        orders = (try? c.decodeIfPresent(String.self, forKey: .orders)) ?? ""
        sort_index = flexibleInt(c, .sort_index) ?? 0
        created_at_ms = flexibleInt(c, .created_at_ms) ?? 0
        updated_at_ms = flexibleInt(c, .updated_at_ms) ?? 0
        if let value = try? c.decodeIfPresent(Bool.self, forKey: .lead) { lead = value; leadKnown = true }
        needs_you = flexibleInt(c, .needs_you).map { Int($0) }
        questions_open = flexibleInt(c, .questions_open).map { Int($0) }
        routines_freely = (try? c.decodeIfPresent(Bool.self, forKey: .routines_freely)) ?? false
        effort = (try? c.decodeIfPresent(String.self, forKey: .effort)) ?? ""
        speed = (try? c.decodeIfPresent(String.self, forKey: .speed)) ?? ""
        setup_state = (try? c.decodeIfPresent(String.self, forKey: .setup_state)) ?? ""
    }

    /// The placeholder face shown before the first companion exists (never sent to the host).
    static let placeholder = CompanionRow(id: "", name: "Companion")
}

/// R2 crew index row (generated `CompanionCrewEntry`, `companion.crew.list`): a chat a companion started.
extension CompanionCrewEntry: Identifiable, Equatable {
    var id: String { workspace_id + "/" + thread_id }
    static func == (a: CompanionCrewEntry, b: CompanionCrewEntry) -> Bool {
        a.companion_id == b.companion_id && a.workspace_id == b.workspace_id && a.thread_id == b.thread_id && a.title == b.title &&
            a.provider == b.provider && a.status == b.status && a.status_label == b.status_label &&
            a.attention == b.attention && a.needs_you == b.needs_you &&
            a.started_at_ms == b.started_at_ms && a.updated_at_ms == b.updated_at_ms && a.host == b.host
    }
    /// The daemon's `attention` (approval, blocked, failed, running, done, idle), else from `status`.
    var crewAttention: CrewAttention {
        switch attention {
        case "approval": return .approval
        case "blocked": return .blocked
        case "failed": return .failed
        case "running": return .running
        case "done": return .done
        case "idle": return .idle
        default: return CrewAttention(status: status)
        }
    }
}

extension CompanionCrewSummary: Equatable {
    static func == (lhs: CompanionCrewSummary, rhs: CompanionCrewSummary) -> Bool {
        lhs.working_count == rhs.working_count &&
            lhs.needs_you_count == rhs.needs_you_count &&
            lhs.blocked_count == rhs.blocked_count &&
            lhs.done_count == rhs.done_count &&
            lhs.active_count == rhs.active_count &&
            lhs.avatar_ring == rhs.avatar_ring &&
            lhs.label == rhs.label
    }
}

extension CompanionLinkHost: Equatable {
    static func == (lhs: CompanionLinkHost, rhs: CompanionLinkHost) -> Bool {
        lhs.runtime_id == rhs.runtime_id && lhs.label == rhs.label
    }
    /// The machine's name, when the daemon knows more than its id.
    var machine: String? {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == runtime_id ? nil : name
    }
    /// Stands where a local chat's row shows its workspace.
    var placeLabel: String { machine ?? "another machine" }
}

extension CompanionLink: Identifiable, Equatable {
    var id: String { link_id.isEmpty ? workspace_id + "/" + local_thread_id : link_id }
    var displayTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled chat" : title }
    var isNeedsYou: Bool { needs_you || status == "waiting_approval" }
    var isActive: Bool { isNeedsYou || status == "blocked" || status == "running" || status == "sending" || status == "accepted" }
    var displayStatusLabel: String { status_label.isEmpty ? crewStatusLabel(for: status) : status_label }
    static func == (lhs: CompanionLink, rhs: CompanionLink) -> Bool {
        lhs.host == rhs.host &&
            lhs.turn_id == rhs.turn_id &&
            lhs.link_id == rhs.link_id &&
            lhs.workspace_id == rhs.workspace_id &&
            lhs.parent_workspace_id == rhs.parent_workspace_id &&
            lhs.local_thread_id == rhs.local_thread_id &&
            lhs.title == rhs.title &&
            lhs.provider == rhs.provider &&
            lhs.status == rhs.status &&
            lhs.status_label == rhs.status_label &&
            lhs.needs_you == rhs.needs_you &&
            lhs.summary == rhs.summary &&
            lhs.started_at_ms == rhs.started_at_ms &&
            lhs.updated_at_ms == rhs.updated_at_ms &&
            lhs.hidden == rhs.hidden
    }
}

/// Human-readable status label matching `client_core`'s `crewStatusLabel`.
func crewStatusLabel(for status: String) -> String {
    switch status {
    case "running", "sending", "accepted": return "Working"
    case "waiting_approval": return "Needs you"
    case "blocked": return "Blocked"
    case "completed": return "Done"
    case "failed": return "Failed"
    case "aborted", "canceled", "cancelled": return "Stopped"
    case "interrupted": return "Interrupted"
    case "idle", "": return "Idle"
    default: return status
    }
}

/// `companion.list`: the machine's companions, sorted by `sort_index`.
struct CompanionList: Equatable {
    static let maxCompanions = 8

    var revision: Int64 = 0
    var active_id = ""
    var companions: [CompanionRow] = []

    init(revision: Int64 = 0, active_id: String = "", companions: [CompanionRow] = []) {
        self.revision = revision
        self.active_id = active_id
        self.companions = companions.sorted { ($0.sort_index, $0.created_at_ms) < ($1.sort_index, $1.created_at_ms) }
    }

    /// The active companion; a missing or stale `active_id` falls back to the first.
    var active: CompanionRow? { companions.first { $0.id == active_id } ?? companions.first }
    var isFull: Bool { companions.count >= Self.maxCompanions }

    /// Case-insensitive, like the daemon's uniqueness rule.
    func nameTaken(_ name: String, except id: String? = nil) -> Bool {
        companions.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }
}

extension CompanionList: Decodable {
    private enum Keys: String, CodingKey { case revision, active_id, companions }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(revision: flexibleInt(c, .revision) ?? 0,
                  active_id: (try? c.decodeIfPresent(String.self, forKey: .active_id)) ?? "",
                  companions: (try? c.decodeIfPresent([CompanionRow].self, forKey: .companions)) ?? [])
    }
}

/// `companion.create` params. Scope is never sent: a new companion works across all workspaces.
struct CompanionDraft: Encodable, Equatable {
    var name: String
    var look: String = CompanionLook.cubby.rawValue
    var shape: String = CubbyShape.cube.rawValue
    var color: String = "auto"
    var autonomy: String = CompanionAutonomy.steady.rawValue
    var provider: String = ""
    var model: String = ""
    /// R3: omitted when nil (the harness default).
    var effort: String?
    var speed: String?
    var orders: String = ""

    init(name: String, appearance: CompanionAppearance = CompanionAppearance(), autonomy: CompanionAutonomy = .steady,
         provider: String = "", model: String = "", effort: String? = nil, speed: String? = nil, orders: String = "") {
        self.name = cleanCompanionName(name)
        look = appearance.look.rawValue
        shape = appearance.look == .cubby ? appearance.shape.rawValue : CubbyShape.cube.rawValue
        color = appearance.color.wire
        self.autonomy = autonomy.rawValue
        self.provider = provider
        self.model = model
        self.effort = effort.flatMap { $0.isEmpty || isDefaultChoice($0) ? nil : $0 }
        self.speed = speed.flatMap { $0.isEmpty || isDefaultChoice($0) ? nil : $0 }
        self.orders = utf8Prefix(orders, CompanionRow.ordersLimit)
    }
}

/// `companion.update` params: only the fields that are set go on the wire.
struct CompanionPatch: Equatable {
    var name: String?
    var look: CompanionLook?
    var shape: CubbyShape?
    var color: CompanionColorChoice?
    var scope: CompanionScope?
    var scope_workspace_ids: [String]?
    var autonomy: CompanionAutonomy?
    var provider: String?
    var model: String?
    /// R3: "" restores the harness default.
    var effort: String?
    var speed: String?
    var orders: String?
    var sort_index: Int64?
    /// R2: make this companion the lead (the daemon clears the others) or remove it.
    var lead: Bool?
    /// R2: "may create routines freely".
    var routines_freely: Bool?

    var isEmpty: Bool { self == CompanionPatch() }

    /// Sets `appearance` (shape only travels for Cubby; another look keeps its stored shape).
    mutating func setAppearance(_ appearance: CompanionAppearance) {
        look = appearance.look
        if appearance.look == .cubby { shape = appearance.shape }
        color = appearance.color
    }

    /// The JSON params for `id`, with `revision` when the caller wants a stale check.
    func params(id: String, revision: Int64? = nil) -> [String: JSONValue] {
        var out: [String: JSONValue] = ["id": .string(id)]
        if let revision { out["revision"] = .integer(revision) }
        if let name { out["name"] = .string(cleanCompanionName(name)) }
        if let look { out["look"] = .string(look.rawValue) }
        if let shape { out["shape"] = .string(shape.rawValue) }
        if let color { out["color"] = .string(color.wire) }
        if let scope { out["scope"] = .string(scope.rawValue) }
        if let scope_workspace_ids { out["scope_workspace_ids"] = .array(scope_workspace_ids.map { .string($0) }) }
        if let autonomy { out["autonomy"] = .string(autonomy.rawValue) }
        if let provider { out["provider"] = .string(provider) }
        if let model { out["model"] = .string(model) }
        if let effort { out["effort"] = .string(effort) }
        if let speed { out["speed"] = .string(speed) }
        if let orders { out["orders"] = .string(utf8Prefix(orders, CompanionRow.ordersLimit)) }
        if let sort_index { out["sort_index"] = .integer(sort_index) }
        if let lead { out["lead"] = .bool(lead) }
        if let routines_freely { out["routines_freely"] = .bool(routines_freely) }
        return out
    }
}

/// Trims, drops control characters (stopping at the first, like the desktop) and clips to 32 UTF-8 bytes.
func cleanCompanionName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    var scalars = String.UnicodeScalarView()
    for scalar in trimmed.unicodeScalars {
        if scalar.value < 0x20 || scalar.value == 0x7f { break }
        scalars.append(scalar)
    }
    return utf8Prefix(String(scalars), CompanionRow.nameLimit).trimmingCharacters(in: .whitespaces)
}

/// The longest prefix of whole characters within `limit` UTF-8 bytes.
func utf8Prefix(_ value: String, _ limit: Int) -> String {
    guard value.utf8.count > limit else { return value }
    var out = ""
    var used = 0
    for character in value {
        let size = String(character).utf8.count
        if used + size > limit { break }
        out.append(character)
        used += size
    }
    return out
}

/// Name suggestions for the create flow's dice. Nothing is hardcoded as a companion's name.
let companionNameIdeas = ["Juniper", "Otto", "Kai", "Pip", "Nova", "Basil", "Fern", "Milo", "Wren", "Ziggy", "Hazel", "Olive"]

/// A suggestion not already used on this machine.
func suggestCompanionName(taken list: CompanionList?, avoiding current: String = "",
                          pick: ([String]) -> String? = { $0.randomElement() }) -> String {
    let free = companionNameIdeas.filter { $0 != current && !(list?.nameTaken($0) ?? false) }
    return pick(free.isEmpty ? companionNameIdeas : free) ?? "Juniper"
}

/// A new companion works everywhere until its workspaces are set, so a failure there must be said.
let companionScopeNotSet = "Created, but the workspace choice wasn't saved: it works in all your workspaces. Choose them again in its settings."

/// `companionScopeNotSet` for an alert that can appear away from the create form.
func companionScopeWarning(_ name: String) -> String {
    "\(name) was created, but its workspace choice wasn't saved: it works in all your workspaces. Choose them again in \(name)'s settings."
}

/// The daemon's companion error codes as one line for people.
func companionErrorText(_ code: String?) -> String {
    switch code {
    case "invalid_name"?: return "Give your companion a name of up to 32 characters."
    case "duplicate_name"?: return "Another companion already has that name."
    case "too_many_companions"?: return "You can have up to \(CompanionList.maxCompanions) companions."
    case "invalid_look"?, "invalid_shape"?, "invalid_color"?, "invalid_scope"?:
        return "The computer doesn't know that choice yet. Update verde on the computer."
    case "not_found"?: return "That companion was removed on another device."
    case "invalid_params"?, "invalid_autonomy"?:
        return "The computer couldn't accept that change. Check the name, brain and standing orders."
    case "invalid_orders"?: return "Standing orders can be up to \(CompanionRow.ordersLimit) bytes."
    case "invalid_provider"?, "invalid_model"?: return "That brain isn't available on the computer right now."
    case "missing_brain"?: return "Pick a harness and a model for your companion."
    case "companion_busy"?: return "Your companion is working right now. Try again when its current turn finishes."
    case "busy"?: return "Still saving your last change. Try again in a moment."
    case "access_not_saved"?: return "Couldn't switch to Supervised, so this chat still has Full access."
    case "offline"?: return "Connect to the computer to change your companions."
    case "memory_conflict"?: return "This file changed since you opened it, so it was not saved. Your draft is still here."
    case "stale_revision"?, "conflict"?: return "Another device changed your companions. Try again."
    default: return "Couldn't reach your companion. It will retry shortly."
    }
}

// MARK: - Brain switch

/// `companion.brain_switch`: a provider switch that keeps the conversation (brief, then switch).
struct BrainSwitchState: Codable, Equatable {
    var intent_id: String
    /// `pending`, `briefing`, `switched` or `failed`.
    var status: String
    var error_code: String?
    var from: String
    var to: String

    init(intent_id: String, status: String, error_code: String? = nil, from: String, to: String) {
        self.intent_id = intent_id; self.status = status; self.error_code = error_code; self.from = from; self.to = to
    }
    private enum Keys: String, CodingKey { case intent_id, status, error_code, from, to }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        intent_id = try c.decodeIfPresent(String.self, forKey: .intent_id) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "pending"
        error_code = try c.decodeIfPresent(String.self, forKey: .error_code)
        from = try c.decodeIfPresent(String.self, forKey: .from) ?? ""
        to = try c.decodeIfPresent(String.self, forKey: .to) ?? ""
    }
    var inProgress: Bool { status == "pending" || status == "briefing" }
}

private struct BrainSwitchRequest: Encodable {
    var companion_id: String
    var provider: String
    var model: String?
    var brief: Bool
}
private struct BrainSwitchResponse: Decodable { var brain_switch: BrainSwitchState? }
private struct LinksListRequest: Encodable {
    var workspace_id: String
    var parent_thread_id: String
    var fresh: Bool = false
}
private struct LinksListResponse: Decodable { var links: [CrewLink]? }

// MARK: - Crew

/// How a crew row leans; mirrors the desktop `companionAttentionForLink` and its sort rank.
enum CrewAttention: Equatable {
    case approval, blocked, failed, running, done, idle

    init(status: String) {
        switch status {
        case "waiting_approval": self = .approval
        case "blocked": self = .blocked
        case "running": self = .running
        case "failed", "aborted", "interrupted": self = .failed
        case "completed": self = .done
        default: self = .idle
        }
    }
    var rank: Int {
        switch self {
        case .approval, .blocked: return 0
        case .failed: return 1
        case .running: return 2
        case .done: return 3
        case .idle: return 4
        }
    }
    var label: String {
        switch self {
        case .approval: return "Needs approval"
        case .blocked: return "Needs input"
        case .failed: return "Failed"
        case .running: return "Running"
        case .done: return "Done"
        case .idle: return "Idle"
        }
    }
    var needsYou: Bool { self == .approval || self == .blocked }
}

/// One chat the companion delegated to (`chat.links.list` row).
struct CrewLink: Decodable, Equatable, Identifiable {
    /// The machine the chat runs on; nil when it is the companion's own.
    var host: CompanionLinkHost? = nil
    var turn_id: String? = nil
    var link_id: String
    /// The child's workspace; may differ from the companion's home.
    var workspace_id: String
    var parent_workspace_id: String
    var local_thread_id: String
    var title: String
    var provider: String
    var status: String
    var status_label: String
    var needs_you: Bool
    var summary: String
    var started_at_ms: Int64
    var updated_at_ms: Int64
    var hidden: Bool

    var id: String { link_id.isEmpty ? workspace_id + "/" + local_thread_id : link_id }
    var attention: CrewAttention { needs_you ? .approval : CrewAttention(status: status) }
    var displayTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled chat" : title }
    var isNeedsYou: Bool { needs_you || status == "waiting_approval" }
    var isActive: Bool { isNeedsYou || status == "blocked" || status == "running" || status == "sending" || status == "accepted" }
    var displayStatusLabel: String { status_label.isEmpty ? crewStatusLabel(for: status) : status_label }
    /// First line of the child's summary, if any.
    var detail: String? {
        let line = summary.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return line.isEmpty ? nil : line
    }

    init(link_id: String = "", workspace_id: String, parent_workspace_id: String = "", local_thread_id: String, title: String = "",
         provider: String = "", status: String = "idle", status_label: String = "", needs_you: Bool = false, summary: String = "",
         started_at_ms: Int64 = 0, updated_at_ms: Int64 = 0, hidden: Bool = false) {
        self.link_id = link_id
        self.workspace_id = workspace_id
        self.parent_workspace_id = parent_workspace_id
        self.local_thread_id = local_thread_id
        self.title = title
        self.provider = provider
        self.status = status
        self.status_label = status_label
        self.needs_you = needs_you
        self.summary = summary
        self.started_at_ms = started_at_ms
        self.updated_at_ms = updated_at_ms
        self.hidden = hidden
    }

    init(entry: CompanionCrewEntry, parentWorkspaceID: String = "") {
        self.init(
            link_id: entry.id,
            workspace_id: entry.workspace_id,
            parent_workspace_id: parentWorkspaceID,
            local_thread_id: entry.thread_id,
            title: entry.title,
            provider: entry.provider,
            status: entry.status,
            status_label: entry.status_label,
            needs_you: entry.needs_you,
            summary: "",
            started_at_ms: entry.started_at_ms,
            updated_at_ms: entry.updated_at_ms,
            hidden: false
        )
        self.host = entry.host
    }

    init(link: CompanionLink) {
        self.init(
            link_id: link.link_id,
            workspace_id: link.workspace_id,
            parent_workspace_id: link.parent_workspace_id,
            local_thread_id: link.local_thread_id,
            title: link.title,
            provider: link.provider,
            status: link.status,
            status_label: link.status_label,
            needs_you: link.needs_you,
            summary: link.summary,
            started_at_ms: link.started_at_ms,
            updated_at_ms: link.updated_at_ms,
            hidden: link.hidden
        )
        self.host = link.host
        self.turn_id = link.turn_id
    }

    private enum Keys: String, CodingKey {
        case link_id, workspace_id, parent_workspace_id, local_thread_id, title, provider, status, status_label, needs_you, summary, started_at_ms, updated_at_ms, hidden, host, turn_id
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        host = try c.decodeIfPresent(CompanionLinkHost.self, forKey: .host)
        turn_id = try c.decodeIfPresent(String.self, forKey: .turn_id)
        link_id = try c.decodeIfPresent(String.self, forKey: .link_id) ?? ""
        workspace_id = try c.decodeIfPresent(String.self, forKey: .workspace_id) ?? ""
        parent_workspace_id = try c.decodeIfPresent(String.self, forKey: .parent_workspace_id) ?? ""
        local_thread_id = try c.decodeIfPresent(String.self, forKey: .local_thread_id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "idle"
        status_label = try c.decodeIfPresent(String.self, forKey: .status_label) ?? ""
        needs_you = try c.decodeIfPresent(Bool.self, forKey: .needs_you) ?? false
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        started_at_ms = try c.decodeIfPresent(Int64.self, forKey: .started_at_ms) ?? 0
        updated_at_ms = try c.decodeIfPresent(Int64.self, forKey: .updated_at_ms) ?? 0
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
    }
}

/// Visible crew, needs-you first, then newest. A link without a child workspace lives in `home`.
func crewRows(_ links: [CrewLink], home: String) -> [CrewLink] {
    links.filter { !$0.hidden && !$0.local_thread_id.isEmpty }
        .map { link in
            var link = link
            if link.workspace_id.isEmpty { link.workspace_id = link.parent_workspace_id.isEmpty ? home : link.parent_workspace_id }
            return link
        }
        .sorted {
            if $0.attention.rank != $1.attention.rank { return $0.attention.rank < $1.attention.rank }
            if $0.updated_at_ms != $1.updated_at_ms { return $0.updated_at_ms > $1.updated_at_ms }
            return $0.id < $1.id
        }
}

// MARK: - Needs you and status

/// A chat anywhere on the machine that is waiting on the user.
struct NeedsYouItem: Equatable, Identifiable {
    var workspaceID: String
    var threadID: String
    var title: String
    var workspaceLabel: String?
    var reason: String
    var id: String { workspaceID + "/" + threadID }
}

/// The core's one "needs you" set (C8 `attention.needs`) as rows: approvals, input waits and
/// unseen failures across open workspaces, the crew's included. Without it (only the warm-start
/// cache so far) the Home panes' own `needs_you` flags stand in. Unread is never "needs you".
func needsYouItems(attention: AttentionView?, home: HomeView?, workspaces: WorkspacesView?) -> [NeedsYouItem] {
    let labels = Dictionary((workspaces?.items ?? []).map { ($0.workspace_id, $0.label) }, uniquingKeysWith: { a, _ in a })
    func item(_ workspace: String, _ thread: String, _ title: String, _ reason: String) -> NeedsYouItem {
        NeedsYouItem(workspaceID: workspace, threadID: thread, title: title.isEmpty ? "Untitled chat" : title,
                     workspaceLabel: labels[workspace], reason: reason)
    }
    // S39: the core's list only (C11). Unseen failures have their own list (`failedItems`).
    guard let attention else { return [] }
    return attention.needs.map { item($0.workspace_id, $0.thread_id, $0.title, needReason($0.kind)) }
}

/// B1: the core's unseen failures (C11), listed under the companion's "1 failed" pill.
func failedItems(attention: AttentionView?, workspaces: WorkspacesView?) -> [NeedsYouItem] {
    let labels = Dictionary((workspaces?.items ?? []).map { ($0.workspace_id, $0.label) }, uniquingKeysWith: { a, _ in a })
    return (attention?.failed ?? []).map {
        NeedsYouItem(workspaceID: $0.workspace_id, threadID: $0.thread_id, title: $0.title.isEmpty ? "Untitled chat" : $0.title,
                     workspaceLabel: labels[$0.workspace_id], reason: "Failed")
    }
}

/// The badge count: the core's `needs_you` (failures are listed, never counted).
func needsYouBadge(attention: AttentionView?, items: [NeedsYouItem]) -> Int {
    attention.map { Int($0.needs_you) } ?? 0
}

func needReason(_ kind: AttentionKind) -> String {
    switch kind {
    case .needs_approval: return "Needs approval"
    case .blocked: return "Needs input"
    case .failed: return "Failed"
    case .unread: return "Unread"
    }
}

/// One row of the sheet's activity panel: a crew chat or another chat running on the machine.
struct ActivityItem: Equatable, Identifiable {
    var workspaceID: String
    var threadID: String
    var title: String
    var attention: CrewAttention
    /// Linked to the companion's chat (`chat.links.list`), not just running elsewhere.
    var crew: Bool
    /// The machine a crew chat runs on when it is another one.
    var host: CompanionLinkHost? = nil
    var id: String { workspaceID + "/" + threadID }
}

/// The activity panel: the companion's crew first (in `crewRows` order), then every other chat
/// running on the machine (Home chat panes and workspace thread statuses), deduplicated by
/// workspace + thread. Chats waiting on the user belong to "Needs you"; the companion's own chat
/// shows as "working" in the header instead, and other companion chats (`hidden` thread ids) stay
/// behind the bubble.
func activityItems(crew: [CrewLink], home: HomeView?, workspaces: WorkspacesView?,
                   companion: (workspace: String, thread: String)?, hidden: Set<String> = []) -> [ActivityItem] {
    var seen = Set<String>()
    var items: [ActivityItem] = []
    func add(_ workspace: String, _ thread: String, _ title: String, _ attention: CrewAttention, crew: Bool, host: CompanionLinkHost? = nil) {
        if let companion, companion.workspace == workspace, companion.thread == thread { return }
        guard !thread.isEmpty, !hidden.contains(thread), seen.insert(workspace + "/" + thread).inserted else { return }
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        items.append(ActivityItem(workspaceID: workspace, threadID: thread, title: clean.isEmpty ? "Untitled chat" : clean,
                                  attention: attention, crew: crew, host: host))
    }
    for link in crew { add(link.workspace_id, link.local_thread_id, link.displayTitle, link.attention, crew: true, host: link.host) }
    // S39: running chats are the core's (C11), the same set Home lists under Running.
    for workspace in workspaces?.items ?? [] {
        for thread in workspace.threads where coreChatState(thread.state) == .running && !thread.archived && !isSubagent(thread) {
            add(thread.workspace_id, thread.thread_id, thread.title, .running, crew: false)
        }
    }
    return items
}


/// Every companion's own chat. Sidebar and workspace lists hide them; the bubble and sheet are their way in.
func companionThreadIDs(_ list: CompanionList?) -> Set<String> {
    Set((list?.companions ?? []).map(\.thread_id).filter { !$0.isEmpty })
}

struct CompanionPresence: Equatable {
    var state: CompanionAvatarState
    /// The companion's own chat failed.
    var failure: Bool
    /// The host is reachable; offline draws the still pose without a badge.
    var connected: Bool
    var status: String
    /// The avatar's corner badge: off while offline (paused is not an error).
    var badges: Bool { connected }
}

/// State and one-line status from real state only: needing the user outranks work, nothing looks
/// busy unless the companion's turn or a crew chat is actually running, and an offline host pauses.
/// The companion's own turn with nothing delegated reads as thinking; crew running reads as working.
func companionPresence(needsYou: Int, crewRunning: Int, working: Bool, failed: Bool, connected: Bool) -> CompanionPresence {
    let state: CompanionAvatarState
    if !connected { state = .blocked }
    else if needsYou > 0 { state = .waiting }
    else if crewRunning > 0 { state = .working }
    else if working { state = .thinking }
    else if failed { state = .blocked }
    else { state = .idle }
    let status: String
    if !connected { status = "Waiting for the host" }
    else if needsYou > 0 { status = needsYou == 1 ? "1 thing needs you" : "\(needsYou) things need you" }
    else if failed { status = "Needs a look" }
    else if working && crewRunning > 0 { status = "Working · \(crewRunning) running" }
    else if working { status = "Working…" }
    else if crewRunning > 0 { status = crewRunning == 1 ? "1 chat running" : "\(crewRunning) chats running" }
    else { status = "Ready when you are" }
    return CompanionPresence(state: state, failure: failed, connected: connected, status: status)
}

let companionSuggestions = [
    "What's running across my workspaces right now?",
    "Check every workspace for chats that need me.",
    "Start the dev servers for this workspace and watch them.",
]

// MARK: - RPC

/// Contract §4 methods plus the crew and brain-switch calls that carried over from v1.
enum CompanionMethod: String {
    case list = "companion.list"
    case create = "companion.create"
    case update = "companion.update"
    case delete = "companion.delete"
    case setActive = "companion.set_active"
    case newConversation = "companion.new_conversation"
    /// R2 @mention: a message to the companion's thread from another chat.
    case ask = "companion.ask"
    case activityRefresh = "companion.activity.list"
    case memoryRefresh = "companion.memory.read"
    case needsYouRefresh = "companion.needs_you.list"
    case crewIndexRefresh = "companion.crew.list"
    case memoryWrite = "companion.memory.write"
    case memoryUndo = "companion.memory.undo"
    /// The companion's private skills (SKILL.md files in its own folder).
    case skillsRefresh = "companion.skill.list"
    case skillOpen = "companion.skill.read"
    case skillWrite = "companion.skill.write"
    case skillRemove = "companion.skill.remove"
    /// Files and media shared in the companion's chat: the first page, and the next one.
    case filesRefresh = "companion.file.list"
    case filesMore = "companion.file.list.more"
    case routineResolve = "companion.routine.resolve"
    case accessResolve = "companion.access.resolve"
    /// R5: Approve/Deny on a `self_change` card.
    case selfChangeResolve = "companion.self_change.resolve"
    /// Snooze/Dismiss/Retire a pending user decision card.
    case decisionUpdate = "companion.decision.update"
    case linksList = "chat.links.list"
    case brainSwitch = "companion.brain.switch"
    /// R9.1 standing rules and R9.3 commitments.
    case ruleList = "companion.rule.list"
    case ruleUpsert = "companion.rule.upsert"
    case ruleDelete = "companion.rule.delete"
    case commitmentList = "companion.commitment.list"
    case commitmentUpdate = "companion.commitment.update"
    /// R10: one self-change record (`companion.change.get`, or `companion.change.for_tool` by tool call).
    case changeLoad = "companion.change.get"
    /// Standing "let this companion decide" preferences, and the log of who decided what.
    case delegationList = "companion.delegation.list"
    case delegationUpsert = "companion.delegation.upsert"
    case delegationDelete = "companion.delegation.delete"
    case decisionAudit = "companion.decision.audit.list"
}

enum CompanionRPCError: Error, Equatable {
    /// This build's host core can't issue the method, or the host doesn't know it.
    case unsupported
    /// `stale_revision`: someone else changed the companions first; re-list.
    case conflict
    case remote(code: String)
    case invalidResponse

    var code: String? {
        switch self {
        case .conflict: return "stale_revision"
        case .remote(let code): return code
        default: return nil
        }
    }
}

/// Sends one companion call for the active host and returns its JSON `result`. Errors map the daemon
/// code (`stale_revision`, `method_not_found`, ...) onto `CompanionRPCError`.
protocol CompanionRPC: AnyObject {
    func call(_ method: CompanionMethod, params: Data) async throws -> Data
}

private struct MutationResponse: Decodable {
    var revision: Int64
    var companion: CompanionRow?
    var active_id: String?
    private enum Keys: String, CodingKey { case revision, companion, active_id }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let value = try? c.decodeIfPresent(Int64.self, forKey: .revision) { revision = value }
        else { revision = Int64((try? c.decodeIfPresent(String.self, forKey: .revision)) ?? "") ?? 0 }
        companion = try? c.decodeIfPresent(CompanionRow.self, forKey: .companion)
        active_id = try? c.decodeIfPresent(String.self, forKey: .active_id)
    }
}

/// Typed companion calls.
struct CompanionClient {
    let rpc: CompanionRPC

    private func send(_ method: CompanionMethod, _ params: [String: JSONValue]) async throws -> Data {
        try await rpc.call(method, params: JSONEncoder().encode(JSONValue.object(params)))
    }

    func list() async throws -> CompanionList {
        let data = try await rpc.call(.list, params: Data("{}".utf8))
        guard let list = try? JSONDecoder().decode(CompanionList.self, from: data) else { throw CompanionRPCError.invalidResponse }
        return list
    }

    func create(_ draft: CompanionDraft) async throws -> (revision: Int64, companion: CompanionRow?) {
        let data = try await rpc.call(.create, params: JSONEncoder().encode(draft))
        guard let reply = try? JSONDecoder().decode(MutationResponse.self, from: data) else { throw CompanionRPCError.invalidResponse }
        return (reply.revision, reply.companion)
    }

    func update(_ id: String, _ patch: CompanionPatch, revision: Int64? = nil) async throws -> (revision: Int64, companion: CompanionRow?) {
        let data = try await send(.update, patch.params(id: id, revision: revision))
        guard let reply = try? JSONDecoder().decode(MutationResponse.self, from: data) else { throw CompanionRPCError.invalidResponse }
        return (reply.revision, reply.companion)
    }

    func delete(_ id: String) async throws -> Int64 {
        let data = try await send(.delete, ["id": .string(id)])
        guard let reply = try? JSONDecoder().decode(MutationResponse.self, from: data) else { throw CompanionRPCError.invalidResponse }
        return reply.revision
    }

    /// Archives the companion's current thread and starts a fresh one; the answer is the row with its new `thread_id`.
    func newConversation(_ id: String) async throws -> (revision: Int64, companion: CompanionRow?) {
        let data = try await send(.newConversation, ["id": .string(id)])
        guard let reply = try? JSONDecoder().decode(MutationResponse.self, from: data) else { throw CompanionRPCError.invalidResponse }
        return (reply.revision, reply.companion)
    }

    /// R2 @mention (`companion_ask`): "(from <workspace>/<chat>) <text>" on the companion's thread.
    func ask(_ id: String, text: String, workspace: String, thread: String) async throws {
        _ = try await send(.ask, ["id": .string(id), "text": .string(text), "workspace_id": .string(workspace), "thread_id": .string(thread)])
    }

    /// One R2 call that only needs its receipt: panel refreshes and card resolutions.
    func perform(_ method: CompanionMethod, _ params: [String: JSONValue]) async throws {
        _ = try await send(method, params)
    }

    func setActive(_ id: String) async throws -> (revision: Int64, activeID: String) {
        let data = try await send(.setActive, ["id": .string(id)])
        guard let reply = try? JSONDecoder().decode(MutationResponse.self, from: data) else { throw CompanionRPCError.invalidResponse }
        return (reply.revision, reply.active_id ?? id)
    }

    /// Switches the companion's provider on the same conversation (`brief`: the outgoing brain
    /// writes a handoff brief first). Returns the switch as the host reports it.
    func switchBrain(companionID: String, provider: String, model: String?, brief: Bool) async throws -> BrainSwitchState? {
        let params = try JSONEncoder().encode(BrainSwitchRequest(companion_id: companionID, provider: provider,
                                                                 model: model?.isEmpty == false ? model : nil, brief: brief))
        let data = try await rpc.call(.brainSwitch, params: params)
        return (try? JSONDecoder().decode(BrainSwitchResponse.self, from: data))?.brain_switch
    }

    func crew(workspace: String, thread: String, fresh: Bool = false) async throws -> [CrewLink] {
        let params = try JSONEncoder().encode(LinksListRequest(workspace_id: workspace, parent_thread_id: thread, fresh: fresh))
        let data = try await rpc.call(.linksList, params: params)
        guard let response = try? JSONDecoder().decode(LinksListResponse.self, from: data), let links = response.links else { throw CompanionRPCError.invalidResponse }
        return links
    }
}

// MARK: - Sheet summary

enum SummaryTone: Equatable { case attention, busy, failure, quiet }

/// The header's short status suffix ("· working"). What waits on you shows once, in the strip's
/// "needs you" capsule below, never in the header too (I11-3, U1 iPad).
func companionStatusSuffix(needsYou: Int, crewRunning: Int, working: Bool, failed: Bool, connected: Bool, failedChats: Int = 0) -> (text: String, tone: SummaryTone) {
    if !connected { return ("offline", .quiet) }
    // Pass 16: the status says something waits; the strip's capsule carries the count.
    if needsYou > 0 { return ("needs you", .attention) }
    // B1: an unseen failure is never "ready".
    if failedChats > 0 { return ("a chat failed", .failure) }
    if failed { return ("needs a look", .failure) }
    if working { return ("working", .busy) }
    if crewRunning > 0 { return ("\(crewRunning) running", .busy) }
    return ("ready", .quiet)
}

/// The summary strip's expandable panels.
enum CompanionPanel: Equatable { case needs, failed, activity }

/// "1 failed", "2 failed"; nil hides the pill (B1).
func failedSummary(_ count: Int) -> String? { count > 0 ? "\(count) failed" : nil }

/// The panel the header's count opens; nil when the suffix shows no count. Mirrors
/// `companionStatusSuffix`, so every count in the header has a capsule to expand.
func companionHeaderPanel(needsYou: Int, running: Int, working: Bool, failed: Bool, connected: Bool, failedChats: Int = 0) -> CompanionPanel? {
    if !connected { return nil }
    if needsYou > 0 { return .needs }
    if failedChats > 0 { return .failed }
    if failed || working { return nil }
    return running > 0 ? .activity : nil
}

/// The "needs you" capsule; nil hides it.
func needsSummary(_ count: Int) -> String? { count > 0 ? needsYouCount(count) : nil }

/// "1 needs you", "3 need you".
func needsYouCount(_ count: Int) -> String { count == 1 ? "1 needs you" : "\(count) need you" }

/// The crew capsule ("2 running · 1 done"); nil when there is no crew.
func crewSummary(_ crew: [CrewLink]) -> String? { attentionSummary(crew.map(\.attention)) }

/// The activity capsule (crew plus other running chats); nil when nothing is listed.
func activitySummary(_ items: [ActivityItem]) -> String? { attentionSummary(items.map(\.attention)) }

private func attentionSummary(_ list: [CrewAttention]) -> String? {
    guard !list.isEmpty else { return nil }
    func count(_ match: (CrewAttention) -> Bool) -> Int { list.filter(match).count }
    let parts = [
        (count { $0 == .running }, "running"),
        (count { $0.needsYou }, "waiting"),
        (count { $0 == .failed }, "failed"),
        (count { $0 == .done }, "done"),
    ].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
    return parts.isEmpty ? "\(list.count) idle" : parts.joined(separator: " · ")
}

// MARK: - Brain

/// The companion's chat as far as a brain change is concerned.
enum BrainThreadState: Equatable {
    /// No chat yet: only the roster changes (the first chat uses it).
    case noChat
    /// A chat that never sent anything: even the provider can change in place.
    case empty
    case committed
}

enum BrainChange: Equatable {
    /// Save to the roster only (the first chat uses it).
    case rosterOnly
    /// Same provider: change the current chat's settings through the composer.
    case inPlace
    /// A new provider on a chat with nothing to hand off: the host switches at once.
    case switchNow
    /// A new provider mid-conversation: confirm, then the outgoing brain briefs its successor on
    /// the same chat.
    case handoff
}

func classifyBrainChange(currentProvider: String, newProvider: String, thread: BrainThreadState) -> BrainChange {
    if thread == .noChat { return .rosterOnly }
    if newProvider.isEmpty || newProvider == currentProvider { return .inPlace }
    return thread == .empty ? .switchNow : .handoff
}

/// R3: the fields of a composer selection that differ from `row`'s brain. A default model choice
/// (or none) leaves the model alone; a default effort or speed is "" (the harness default).
func companionBrainPatch(_ row: CompanionRow, model modelID: String?, effort: String?, speed: String?) -> CompanionPatch {
    var patch = CompanionPatch()
    if let modelID, !isDefaultChoice(modelID), modelID != row.model { patch.model = modelID }
    if let effort {
        let value = isDefaultChoice(effort) ? "" : effort
        if value != row.effort { patch.effort = value }
    }
    if let speed {
        let value = isDefaultChoice(speed) ? "" : speed
        if value != row.speed { patch.speed = value }
    }
    return patch
}

/// What `row` has saved, as a composer selection ("" is the harness default). Access is the chat's own.
func companionSavedSelection(_ row: CompanionRow) -> ChatSelection {
    func value(_ saved: String) -> String? { saved.isEmpty ? nil : saved }
    return ChatSelection(provider: value(row.provider), model: value(row.model), effort: value(row.effort), speed: value(row.speed))
}

/// Why a choice made in the companion's composer wasn't saved. Same wording as Android's `brainSaveError`.
func companionBrainErrorText(_ code: String?) -> String {
    switch code {
    case "offline"?, "unavailable"?, "not_loaded"?: return "Couldn't reach the computer, so that change wasn't saved."
    // Sent, but the answer never came: it may have been saved.
    case nil, "failed"?, "network"?, "timeout"?, "cancelled"?, "server_unavailable"?:
        return "Lost the connection while saving. Check the setting and try again."
    case "insufficient_scope"?, "scope_denied"?: return "This phone isn't allowed to change companions. Pair again with chat access."
    case "companion_busy"?: return "Your companion is still working. Wait for the current turn to finish, then try again."
    case "not_found"?: return "That companion was removed on another device."
    default: return "The computer didn't accept that change, so it wasn't saved."
    }
}

/// R3: an effort or speed choice as the composer would pick it: the catalog's selection when it is
/// offered, else "" (the harness default) when the catalog has a default entry, else its first choice.
func companionDefaultSetting(selection: String?, choices: [ChatChoice]) -> String {
    if let selection, !isDefaultChoice(selection), choices.contains(where: { $0.id == selection }) { return selection }
    if choices.isEmpty || choices.contains(where: { isDefaultChoice($0.id) }) { return "" }
    return choices[0].id
}

/// R1: the harness a new companion starts with: the new-chat default when it is offered, else
/// Claude, else the first harness that can run. "" only while nothing has loaded.
func companionDefaultProvider(current: String?, providers: [ChatChoice]) -> String {
    let usable = providers.filter(\.enabled)
    if let current, !current.isEmpty, usable.contains(where: { $0.id == current }) { return current }
    return usable.first { $0.id == "claude" }?.id ?? usable.first?.id ?? ""
}

/// R1: a concrete model for a harness, the one its composer would pick: the catalog's selected
/// model, or the model a "default" choice resolves to (`defaultLabel`), else the first real model.
/// Falls back to the first entry so a companion never saves an empty model.
func companionDefaultModel(selection: String?, models: [ChatChoice], defaultLabel: String? = nil) -> String {
    let real = models.filter { !isDefaultChoice($0.id) }
    if let selection, !isDefaultChoice(selection), models.isEmpty || models.contains(where: { $0.id == selection }) { return selection }
    if let defaultLabel, let named = real.first(where: { $0.label == defaultLabel }) { return named.id }
    return real.first { $0.enabled }?.id ?? real.first?.id ?? models.first?.id ?? ""
}

/// "Claude · Opus 5.6 · High"; defaults are left out.
func brainLabel(provider: String, model: String?, effort: String?) -> String {
    let parts = [provider, model ?? "", effort ?? ""].filter { !$0.isEmpty && $0 != "Default" && $0 != "Auto" }
    return parts.isEmpty ? "Default brain" : parts.joined(separator: " · ")
}

/// The companion's brain as one name everywhere (I6-6): "Codex · GPT-6.1 Sol", using the
/// composer catalog's model label when known (an unset model is the catalog's first).
func companionBrainName(provider: String, models: [ChatChoice], model: String?, defaultLabel: String? = nil) -> String {
    let modelName = models.isEmpty ? model : composerModelLabel(models, value: model, defaultLabel: defaultLabel)
    return brainLabel(provider: providerDisplayName(provider), model: modelName, effort: nil)
}

/// A provider id as people know it, preferring the host's own label.
func providerDisplayName(_ id: String, choices: [ChatChoice] = []) -> String {
    if let label = choices.first(where: { $0.id == id })?.label, !label.isEmpty { return label }
    switch id {
    case "": return ""
    case "codex": return "Codex"
    case "opencode": return "OpenCode"
    case "fx": return "FX"
    default: return id.prefix(1).uppercased() + id.dropFirst()
    }
}

func brainSwitchTitle(name: String, provider: String) -> String { "Switch \(name) to \(provider)?" }

func brainSwitchMessage(name: String, from: String, to: String) -> String {
    "\(name) keeps this conversation. \(from) will write a quick handoff brief first, then \(to) takes over with the brief and recent history."
}

/// The sheet's progress line for a brain switch; nil once it's done.
func brainSwitchStatusText(_ state: BrainSwitchState?, name: String, providerName: (String) -> String = { providerDisplayName($0) }) -> String? {
    guard let state else { return nil }
    switch state.status {
    case "pending", "briefing": return "Handing off to \(providerName(state.to))…"
    case "failed": return brainSwitchErrorText(state.error_code, name: name)
    default: return nil
    }
}

func newConversationMessage(name: String) -> String {
    "\(name) starts fresh with its current brain. This conversation is archived on the computer."
}

func brainSwitchErrorText(_ code: String?, name: String) -> String {
    switch code {
    case "companion_busy"?: return "\(name) is working right now. Switch when the current turn finishes."
    case "provider_unavailable"?: return "That provider isn't available on the computer right now."
    default: return "Couldn't switch \(name)'s brain."
    }
}

// MARK: - R2 panels

/// A panel selector's `{data: …}` envelope, read leniently.
struct CompanionPanelQuery<T: Decodable>: Decodable { var data: T? }

/// `companion.access.resolve` actions on a workspace request.
enum CompanionAccessAction: String { case allowOnce = "allow_once", add, deny }

/// R2 needs-you card kinds.
/// R2 needs-you card kinds (R4: no budget cards; unknown kinds show as "open the chat").
enum CompanionCardKind: String {
    case approval, routineProposal = "routine_proposal", workspaceRequest = "workspace_request", blocked
    /// R5: the companion asks to raise its own autonomy or to create routines freely.
    case selfChange = "self_change"
    /// Durable pending user decision waiting on a clear user answer.
    case decision
}

/// R5: "Setting up · Juniper is getting to know you".
func companionSetupNote(name: String) -> String { "Setting up · \(name) is getting to know you" }

extension CompanionNeedsYouCard: Identifiable {
    /// Unknown kinds from a newer host show as plain "open the chat" cards.
    var cardKind: CompanionCardKind? { CompanionCardKind(rawValue: kind) }
    /// Raw crew blockers are private. With structured questions, the global inbox
    /// supplies decisions. Provider approvals keep their original authorization flow.
    func visibleToHuman(structured: Bool) -> Bool {
        cardKind != .blocked && kind != "failed" && kind != "budget" && !(structured && cardKind == .decision)
    }

    /// A stable key for lists: the daemon's id, else the request it answers.
    var cardKey: String { [kind, id, turn_id, call_id, schedule_id, request_id].joined(separator: "|") }
}
