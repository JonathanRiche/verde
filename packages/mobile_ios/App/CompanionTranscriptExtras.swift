import SwiftUI

/*
 * R2: what a companion's transcript shows between its messages. Crew chats appear as pills at the
 * time they were opened (not pinned on top), with an approval card under a crew chat that waits on
 * the user, and a `remember` tool call is followed by a "Remembered: …" chip with Undo. The
 * transcript asks `after(item, from, until)` for each row; only the companion's own conversation
 * sets the environment value.
 */

struct CompanionTranscriptExtras: Equatable {
    /// Everything the extras depend on besides the rows (companion, crew, opening times, cards).
    /// Equal keys mean equal extras, so a parent re-render with nothing new doesn't count as a change.
    var key: String = ""
    /// Extra content after `item`: its own chips always (R8: anchored at the tool row or the group
    /// holding it, whatever its time), plus crew opened in [`from`, `until`) when `timed` (nil `from`:
    /// anything earlier too; nil `until`: anything later).
    let after: (_ item: TranscriptItem, _ from: Int64?, _ until: Int64?, _ timed: Bool) -> AnyView?

    static func == (a: CompanionTranscriptExtras, b: CompanionTranscriptExtras) -> Bool { !a.key.isEmpty && a.key == b.key }
}

/// Chips parsed from tool rows (Remembered and self tools), once per row version instead of on
/// every render of every row. A row's version is its id, tool status and input/output sizes.
final class CompanionChipCache: @unchecked Sendable {
    struct Chips: Equatable {
        var remembered: [RememberedEntry] = []
        var selfTools: [SelfToolChip] = []
        /// R9.1 `add_rule` / `update_rule` / `remove_rule`.
        var rules: [RuleToolChip] = []
        var isEmpty: Bool { remembered.isEmpty && selfTools.isEmpty && rules.isEmpty }
    }
    static let shared = CompanionChipCache()
    static let limit = 4000
    private let lock = NSLock()
    private var entries: [String: Chips] = [:]
    private(set) var parses = 0

    /// The version key of a tool row; nil for rows without a tool (they never carry chips).
    static func key(_ row: ChatRow) -> String? {
        guard let tool = row.tool else { return nil }
        return [row.id, tool.status, String(tool.input?.utf8.count ?? 0), String(tool.output?.utf8.count ?? 0),
                tool.error == nil ? "" : "e"].joined(separator: "|")
    }

    func chips(_ rows: [ChatRow]) -> Chips {
        var out = Chips()
        for row in rows {
            guard let key = Self.key(row) else { continue }
            lock.lock()
            let cached = entries[key]
            lock.unlock()
            let chips: Chips
            if let cached { chips = cached } else {
                chips = Chips(remembered: rememberedEntries([row]), selfTools: selfToolChips([row]), rules: ruleToolChips([row]))
                lock.lock()
                if entries.count >= Self.limit { entries.removeAll(keepingCapacity: true) }
                entries[key] = chips
                parses += 1
                lock.unlock()
            }
            out.remembered += chips.remembered
            out.selfTools += chips.selfTools
            out.rules += chips.rules
        }
        return out
    }
}

private struct CompanionTranscriptExtrasKey: EnvironmentKey { static let defaultValue: CompanionTranscriptExtras? = nil }

extension EnvironmentValues {
    var companionTranscriptExtras: CompanionTranscriptExtras? {
        get { self[CompanionTranscriptExtrasKey.self] }
        set { self[CompanionTranscriptExtrasKey.self] = newValue }
    }
}

/// When a transcript item happened, if it carries a time.
func transcriptItemTime(_ item: TranscriptItem) -> Int64? {
    switch item {
    case .message(let row), .tool(let row), .think(let row), .diff(let row), .notice(let row), .usage(let row, _),
         .childNotification(let row, _), .routine(let row), .decisionResolved(let row, _), .delegation(let row, _):
        return row.created_at_ms
    case .toolGroup(let rows, _), .background(let rows), .crewExchange(_, let rows): return rows.first?.created_at_ms
    case .working, .approval: return nil
    }
}

/// Per item, the time window its extras cover: from its own time to the next timed item's. The
/// first timed item also takes anything earlier; untimed items take nothing.
func transcriptInsertWindows(_ times: [Int64?]) -> [(from: Int64?, until: Int64?)?] {
    let first = times.firstIndex { $0 != nil }
    var out: [(from: Int64?, until: Int64?)?] = Array(repeating: nil, count: times.count)
    var next: Int64?
    for index in times.indices.reversed() {
        guard let time = times[index] else { continue }
        out[index] = (from: index == first ? nil : time, until: next)
        next = time
    }
    return out
}

/// Whether `time` falls in a window.
func transcriptWindowContains(_ time: Int64, from: Int64?, until: Int64?) -> Bool {
    (from.map { time >= $0 } ?? true) && (until.map { time < $0 } ?? true)
}

/// A `remember` tool call's result: what was remembered and its id for Undo.
struct RememberedEntry: Equatable, Identifiable {
    var memoryID: String
    var text: String
    /// R10: the event behind the chip, for "Show what changed".
    var change: CompanionChangeRef? = nil
    var id: String { memoryID }
}

private func jsonString(_ key: String, in text: String) -> String? {
    guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        // Not a JSON object (a wrapped or truncated result): look for `"key": "value"`.
        guard let range = text.range(of: "\"\(key)\"") else { return nil }
        let rest = text[range.upperBound...].drop { $0 == " " || $0 == ":" }
        guard rest.first == "\"" else { return nil }
        let value = rest.dropFirst().prefix { $0 != "\"" }
        return value.isEmpty ? nil : String(value)
    }
    return object[key] as? String
}

/// `remember` calls among `rows` whose result carries a `memory_id`.
func rememberedEntries(_ rows: [ChatRow]) -> [RememberedEntry] {
    rows.compactMap { row in
        guard let tool = row.tool else { return nil }
        let name = [tool.title ?? "", tool.kind, tool.summary ?? ""].joined(separator: " ").lowercased()
        guard name.contains("remember"), !name.contains("forget"),
              let output = tool.output, let id = jsonString("memory_id", in: output), !id.isEmpty else { return nil }
        let text = tool.input.flatMap { jsonString("text", in: $0) } ?? ""
        return RememberedEntry(memoryID: id, text: text,
                               change: companionChangeRef(row, title: "Remembered: " + (text.isEmpty ? "a note" : text)))
    }
}

/// R5: a self tool call (`update_soul`, `update_user`, `update_profile`, `set_autonomy`, `set_scope`,
/// `finish_setup`) or skill tool call (`create_skill`, `update_skill`, `remove_skill`) as a transcript
/// chip. Edits to its files link to the Memory tab, skill changes to the Skills tab.
struct SelfToolChip: Equatable, Identifiable {
    var id: String
    var text: String
    var memoryLink: Bool
    /// R10: the event behind the chip; nil for chips that change nothing (finish_setup).
    var change: CompanionChangeRef? = nil
    var skillsLink = false

    /// The text without its emoji, for VoiceOver.
    var spoken: String { text.replacingOccurrences(of: "✏️ ", with: "").replacingOccurrences(of: "🧩 ", with: "") }
}

private func skillName(in output: String?) -> String? {
    guard let head = output.map({ String($0.prefix(1000)) }),
          let field = head.range(of: #"\\?"name\\?"\s*:\s*\\?"[a-z0-9-]{1,64}\\?""#, options: .regularExpression) else { return nil }
    let value = head[field].drop { $0 != ":" }
    return value.range(of: "[a-z0-9-]+", options: .regularExpression).map { String(value[$0]) }
}

/// "🧩 Created skill: triage" for a finished `create_skill`, `update_skill` or `remove_skill` call, else nil.
private func skillToolChipText(_ name: String, input: String, output: String?) -> String? {
    let verb: String
    if name.contains("create_skill") { verb = "Created" }
    else if name.contains("update_skill") { verb = "Updated" }
    else if name.contains("remove_skill") { verb = "Removed" }
    else { return nil }
    // Some providers don't send their input as JSON; the result names the skill too.
    guard let skill = jsonString("name", in: input) ?? skillName(in: output), !skill.isEmpty else { return "🧩 \(verb) a skill" }
    return "🧩 \(verb) skill: \(skill)"
}

/// Verde answered a finished call with `{"ok":false,...}` (quotes may be escaped in MCP content): nothing changed.
func toolRefused(_ output: String?) -> Bool {
    guard let output else { return false }
    return String(output.prefix(200)).range(of: #"\\?"ok\\?"\s*:\s*false"#, options: .regularExpression) != nil
}

/// Nothing has changed before a call is done, or when it was stopped or denied.
private let undoneToolStatuses: Set<String> = ["running", "pending", "in_progress", "cancelled", "denied", "error", "failed"]

/// The self tool chips among `rows` (only completed calls).
func selfToolChips(_ rows: [ChatRow]) -> [SelfToolChip] {
    rows.compactMap { row in
        guard let tool = row.tool, tool.error?.isEmpty ?? true, !undoneToolStatuses.contains(tool.status.lowercased()), !toolRefused(tool.output) else { return nil }
        let name = [tool.title ?? "", tool.kind, tool.summary ?? ""].joined(separator: " ").lowercased()
        let input = tool.input ?? ""
        if let text = skillToolChipText(name, input: input, output: tool.output) {
            return SelfToolChip(id: row.id, text: text, memoryLink: false, change: companionChangeRef(row, title: text), skillsLink: true)
        }
        let chip: (String, Bool)?
        if name.contains("update_soul") { chip = ("✏️ Updated personality", true) }
        else if name.contains("update_user") { chip = ("✏️ Updated what it knows about you", true) }
        else if name.contains("update_profile") {
            if let renamed = jsonString("name", in: input), !renamed.isEmpty { chip = ("✏️ Renamed to \(renamed)", true) }
            else if jsonString("look", in: input) != nil || jsonString("shape", in: input) != nil || jsonString("color", in: input) != nil {
                chip = ("✏️ Changed its look", false)
            } else { chip = ("✏️ Updated its profile", true) }
        }
        else if name.contains("set_autonomy") {
            let level = jsonString("level", in: input).map { CompanionAutonomy(wire: $0).label } ?? ""
            chip = (level.isEmpty ? "✏️ Changed autonomy" : "✏️ Autonomy: \(level)", false)
        }
        else if name.contains("set_scope") { chip = ("✏️ Changed where it works", false) }
        else if name.contains("finish_setup") { chip = ("✓ Setup finished", true) }
        else if name.contains("forget") {
            // R10: `forget` gets a chip too, so its record can be opened. Forgotten text is never shown again.
            chip = ("🧹 Forgot a memory", true)
        }
        else { chip = nil }
        guard let chip else { return nil }
        let finished = name.contains("finish_setup")
        return SelfToolChip(id: row.id, text: chip.0, memoryLink: chip.1,
                            change: finished ? nil : companionChangeRef(row, title: chip.0))
    }
}

/// The transcript rows an item stands for.
func transcriptItemRows(_ item: TranscriptItem) -> [ChatRow] {
    switch item {
    case .tool(let row): return [row]
    case .toolGroup(let rows, _), .crewExchange(_, let rows): return rows
    default: return []
    }
}

/// "Remembered: …" with Undo (`companion.memory.undo`).
struct RememberedChip: View {
    let entry: RememberedEntry
    /// R10: where "Show what changed" loads from; nil keeps the plain label.
    var change: CompanionChangeContext? = nil
    let undo: () async -> String?
    @State private var undone = false
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                let label = HStack(spacing: 6) {
                    Image(systemName: undone ? "arrow.uturn.backward" : "brain").font(.system(size: 11)).foregroundStyle(VerdeTheme.accent)
                        .accessibilityHidden(true)
                    Text(undone ? "Forgotten" : "Remembered: " + (entry.text.isEmpty ? "a note" : entry.text))
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(2)
                }
                if let change, let ref = entry.change {
                    CompanionChangeChipButton(ref: ref, context: change,
                                              spoken: undone ? "Forgotten" : "Remembered: " + (entry.text.isEmpty ? "a note" : entry.text),
                                              identifier: "companion-remembered-detail") { label }
                } else {
                    label.textSelection(.enabled)
                }
                if !undone {
                    Button {
                        Task {
                            working = true
                            error = await undo()
                            working = false
                            if error == nil { undone = true }
                        }
                    } label: {
                        Text("Undo").font(VerdeTheme.ui(12, bold: true)).frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(VerdeTheme.accent)
                    .disabled(working)
                    .accessibilityLabel("Undo remember")
                }
            }
            .padding(.horizontal, 10)
            .background(VerdeTheme.accent.opacity(0.08), in: Capsule())
            if let error { Text(error).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.warning) }
        }
        .accessibilityIdentifier("companion-remembered")
    }
}

/// What the extras for `row` depend on, as one string (see `CompanionTranscriptExtras.key`).
func companionTranscriptExtrasKey(row: CompanionRow, crew: [CompanionCrewEntry], opened: [String: Int64], cards: [String],
                                  memoryLink: Bool, rulesLink: Bool = false, skillsLink: Bool = false) -> String {
    var parts = [row.id, row.name, row.thread_id, memoryLink ? "m" : "", rulesLink ? "r" : "", skillsLink ? "s" : ""]
    parts += crew.map { "\($0.id):\($0.title):\($0.status):\($0.attention):\($0.updated_at_ms):\($0.host?.placeLabel ?? "")" }
    parts += opened.sorted { $0.key < $1.key }.map { "\($0.key)@\($0.value)" }
    parts += cards
    return parts.joined(separator: "\u{1f}")
}

/// The extras for `row`'s own conversation: crew pills at their opening time (from the activity
/// log's `chat_opened` when loaded, else the crew row's time), an approval card under a crew chat
/// that waits, and Remembered chips.
@MainActor
func companionTranscriptExtras(model: CompanionModel, row: CompanionRow, open: @escaping (BrowseRoute) -> Void,
                               report: @escaping (String?) -> Void = { _ in },
                               openMemory: (() -> Void)? = nil, openRules: (() -> Void)? = nil,
                               openSkills: (() -> Void)? = nil) -> CompanionTranscriptExtras {
    let crew = model.crewEntries(for: row)
    let labels = model.workspaceLabels
    // R9.1 rule chips name their scope by id; labels resolve when they render.
    let workspaces = model.browse.state.workspaces?.items ?? []
    var opened: [String: Int64] = [:]
    if model.activityView?.companion_id == row.id {
        for event in model.activityView?.events ?? [] where event.kind == "chat_opened" && !event.thread_id.isEmpty {
            opened[event.thread_id] = min(opened[event.thread_id] ?? event.ts_ms, event.ts_ms)
        }
    }
    let openedAt = opened
    let approvals = model.needsYouCards(for: row.id).filter { $0.cardKind == .approval && $0.thread_id != row.thread_id }
    let companionID = row.id
    // R10: chips open their change record from the companion's own thread.
    let changeContext = CompanionChangeContext(model: model, companionID: row.id,
                                               workspaceID: row.workspace_id.isEmpty ? "verde-companions" : row.workspace_id,
                                               threadID: row.thread_id)
    let key = companionTranscriptExtrasKey(row: row, crew: crew, opened: openedAt, cards: approvals.map(\.cardKey),
                                           memoryLink: openMemory != nil, rulesLink: openRules != nil, skillsLink: openSkills != nil)
    return CompanionTranscriptExtras(key: key) { item, from, until, timed in
        let parsed = CompanionChipCache.shared.chips(transcriptItemRows(item))
        let remembered = parsed.remembered
        let selfChips = parsed.selfTools
        let ruleChips = parsed.rules
        let started = timed ? crew.filter { entry in transcriptWindowContains(openedAt[entry.thread_id] ?? entry.updated_at_ms, from: from, until: until) } : []
        guard !remembered.isEmpty || !selfChips.isEmpty || !ruleChips.isEmpty || !started.isEmpty else { return nil }
        return AnyView(VStack(alignment: .leading, spacing: 6) {
            ForEach(selfChips) { chip in
                SelfToolChipView(chip: chip, openMemory: chip.memoryLink ? openMemory : nil, change: changeContext,
                                 openSkills: chip.skillsLink ? openSkills : nil)
            }
            ForEach(ruleChips) { chip in
                RuleToolChipView(chip: chip, scopeLabel: ruleChipScopeLabel(chip, workspaces: workspaces), openRules: openRules,
                                 change: changeContext)
            }
            ForEach(remembered) { entry in
                RememberedChip(entry: entry, change: changeContext) { await model.undoMemory(companionID, memoryID: entry.memoryID) }
            }
            ForEach(started) { entry in
                CrewPill(entry: entry, workspace: entry.host?.placeLabel ?? labels[entry.workspace_id]) {
                    open(.thread(workspace: entry.workspace_id, thread: entry.thread_id))
                }
                ForEach(approvals.filter { $0.thread_id == entry.thread_id }, id: \.cardKey) { card in
                    CompanionNeedsYouCardView(card: card, name: row.name, model: model, open: open, report: report)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4))
    }
}

/// One self tool chip; edits to SOUL/USER and renames open the Memory tab, and skill changes the
/// Skills tab, when it is reachable.
struct SelfToolChipView: View {
    let chip: SelfToolChip
    let openMemory: (() -> Void)?
    /// R10: set in the companion's own thread; the chip then opens "what changed" (Memory or Skills moves into it).
    var change: CompanionChangeContext? = nil
    var openSkills: (() -> Void)? = nil

    private var target: String { chip.skillsLink ? "Skills" : "Memory" }
    private var openTarget: (() -> Void)? { chip.skillsLink ? openSkills : openMemory }

    var body: some View {
        if let change, let ref = chip.change {
            CompanionChangeChipButton(ref: ref, context: change, spoken: chip.spoken,
                                      actionLabel: openTarget == nil ? nil : "Open " + target, action: openTarget,
                                      identifier: "companion-self-chip") {
                CompanionChangeChipLabel(text: chip.text)
            }
        } else {
            plain
        }
    }

    @ViewBuilder private var plain: some View {
        let label = Text(chip.text).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(VerdeTheme.accent.opacity(0.08), in: Capsule())
        if let openTarget {
            Button(action: openTarget) { label.frame(minHeight: 44).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(chip.spoken)
                .accessibilityHint("Opens \(target).")
                .accessibilityIdentifier("companion-self-chip")
        } else {
            label.accessibilityLabel(chip.spoken)
                .accessibilityIdentifier("companion-self-chip")
        }
    }
}
