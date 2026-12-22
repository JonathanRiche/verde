import SwiftUI

/*
 * "🧩 Using skill: <name>" chips. The daemon decides which tool rows opened a skill and attaches
 * `skill_uses`; nothing here reads tool text. A companion's own skill opens in its Skills tab, any
 * other read-only in the file viewer, from the text the host returns for the recorded use.
 */

/// One recorded use in one chat. `path` is the host path, for resolving the skill's own links ("" when unknown).
struct SkillUseTarget: Equatable, Sendable {
    let workspaceID: String
    let threadID: String
    let toolCallID: String
    let name: String
    var path = ""
    /// Set when the use opens in this companion's Skills tab instead of the viewer.
    var companionID: String? = nil
}

/// A chip asking for a skill in a companion's Skills tab.
struct CompanionSkillRequest: Equatable {
    let hostID: String
    let companionID: String
    let name: String
}

/// A use as a chip; a nil `target` is a plain label.
struct SkillUseChip: Equatable, Identifiable {
    let id: String
    let name: String
    let target: SkillUseTarget?

    var text: String { "🧩 Using skill: " + name }
    /// VoiceOver's name for it.
    var spoken: String { target == nil ? "Using skill: " + name : "Open skill " + name }
}

/// What a tap opens; nil when `use` is only a label (`none`, anything newer, or nothing to name it by).
func skillUseTarget(_ use: ChatSkillUse, row: ChatRow, workspaceID: String, threadID: String) -> SkillUseTarget? {
    let call = row.tool?.id ?? ""
    switch use.open {
    case "companion" where !use.companion_id.isEmpty:
        return SkillUseTarget(workspaceID: workspaceID, threadID: threadID, toolCallID: call, name: use.name, path: use.path,
                              companionID: use.companion_id)
    case "file" where !call.isEmpty:
        return SkillUseTarget(workspaceID: workspaceID, threadID: threadID, toolCallID: call, name: use.name, path: use.path)
    default:
        return nil
    }
}

/// The skills opened by an item's tool rows, one chip per entry. A collapsed group shows its rows' chips.
func skillUseChips(_ item: TranscriptItem, workspaceID: String, threadID: String) -> [SkillUseChip] {
    let rows: [ChatRow]
    switch item {
    case .tool(let row), .think(let row), .notice(let row): rows = [row]
    case .toolGroup(let group, _): rows = group
    case .background(let group): rows = group
    default: return []
    }
    return rows.flatMap { row in
        row.skill_uses.enumerated().compactMap { index, use -> SkillUseChip? in
            guard !use.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return SkillUseChip(id: "\(row.id):\(index)", name: use.name,
                                target: skillUseTarget(use, row: row, workspaceID: workspaceID, threadID: threadID))
        }
    }
}

private struct OpenSkillUseKey: EnvironmentKey { static let defaultValue: ((SkillUseTarget) -> Void)? = nil }
private struct OpenCompanionSkillKey: EnvironmentKey { static let defaultValue: ((CompanionSkillRequest) -> Void)? = nil }

extension EnvironmentValues {
    /// Opens a chip's skill from the chat it is in; nil shows plain chips.
    var openSkillUse: ((SkillUseTarget) -> Void)? {
        get { self[OpenSkillUseKey.self] }
        set { self[OpenSkillUseKey.self] = newValue }
    }
    /// Shows a skill in a companion's Skills tab.
    var openCompanionSkill: ((CompanionSkillRequest) -> Void)? {
        get { self[OpenCompanionSkillKey.self] }
        set { self[OpenCompanionSkillKey.self] = newValue }
    }
}

/// Opens a chip's skill: a companion's in its Skills tab, any other in the chat's own file sheet. That
/// sheet is up before the text arrives, so an answer after leaving the chat has nothing to open.
@MainActor
func openSkillUse(_ target: SkillUseTarget, hostID: String?, companion: ((CompanionSkillRequest) -> Void)?,
                  file: (ViewerRequest) -> Void) {
    if let companionID = target.companionID {
        guard let hostID else { return }
        companion?(CompanionSkillRequest(hostID: hostID, companionID: companionID, name: target.name))
    } else {
        file(ViewerRequest.skill(target, hostID: hostID))
    }
}

/// The chips under a tool row, in the self-change chips' look.
struct SkillUseChips: View {
    let chips: [SkillUseChip]
    @Environment(\.openSkillUse) private var openSkillUse

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(chips) { chip in SkillUseChipView(chip: chip, open: openSkillUse) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One chip. Long names are cut on screen; VoiceOver reads them whole.
struct SkillUseChipView: View {
    let chip: SkillUseChip
    let open: ((SkillUseTarget) -> Void)?

    var body: some View {
        if let target = chip.target, let open {
            Button { open(target) } label: {
                CompanionChangeChipLabel(text: chip.text).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel(chip.spoken)
            .accessibilityIdentifier("skill-use-chip")
        } else {
            CompanionChangeChipLabel(text: chip.text)
                .padding(.vertical, 4)
                .accessibilityLabel("Using skill: " + chip.name)
                .accessibilityIdentifier("skill-use-chip")
        }
    }
}

// MARK: - Companion's Skills tab

/// Runs `handle` for a chip's request once it is about this host (and companion, when given).
struct CompanionSkillRequestHandler: ViewModifier {
    let surface: CompanionSurfaceState?
    let hostID: String?
    var companionID: String? = nil
    let handle: (CompanionSkillRequest) -> Void

    private var pending: CompanionSkillRequest? {
        guard let request = surface?.skillRequest, request.hostID == hostID else { return nil }
        if let companionID, companionID != request.companionID { return nil }
        return request
    }

    func body(content: Content) -> some View {
        content.onChange(of: pending, initial: true) { _, request in
            if let request { handle(request) }
        }
    }
}

// MARK: - Viewer

extension ViewerRequest {
    /// A skill's text, read-only, in the chat's own file sheet.
    static func skill(_ target: SkillUseTarget, hostID: String?) -> ViewerRequest {
        ViewerRequest(citation: FileCitation(path: "SKILL.md"), hostID: hostID, workspaceID: target.workspaceID,
                      hostLabel: "Skill", skill: target)
    }
}

/// Why a skill didn't open; the Skills tab's wording where it says the same thing. The same text as Android.
func skillReadErrorText(_ code: String?) -> String {
    switch code {
    case "not_found"?: return "This skill is no longer there."
    case "skill_unreadable"?: return "This skill can't be read."
    case "forbidden"?: return "You don't have access to this skill."
    case "method_not_found"?: return companionSkillErrorText("unsupported")
    default: return companionSkillErrorText(code)
    }
}

extension FileProblem {
    /// Trying again can't change these.
    private static let finalSkillErrors: Set<String> = [
        "skill_too_large", "skill_unreadable", "forbidden", "insufficient_scope", "method_not_found", "unsupported",
    ]
    static func skill(_ code: String?) -> FileProblem {
        FileProblem(title: "Couldn't open this skill", detail: skillReadErrorText(code),
                    retry: !finalSkillErrors.contains(code ?? ""))
    }
}

/// A relative link inside a skill belongs to the skill's folder, not to the chat's workspace.
func skillCitation(_ citation: FileCitation, skillPath: String) -> FileCitation {
    let path = citation.path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), skillPath.hasPrefix("/") else { return citation }
    let folder = (skillPath as NSString).deletingLastPathComponent
    var out = citation
    out.path = (folder == "/" ? "" : folder) + "/" + (path.hasPrefix("./") ? String(path.dropFirst(2)) : path)
    return out
}

extension CoreHost {
    /// Reads a recorded use's SKILL.md (`skill_open`), then closes it so the text isn't held in core
    /// state. The core has one skill open at a time: a newer read replaces this one, which then leaves
    /// the newer one open. Throws only on cancellation.
    func readSkillUse(_ target: SkillUseTarget, wait: Duration = .seconds(20)) async throws -> WorkspaceReadOutcome {
        let id = UUID().uuidString
        skillRead = id
        defer {
            if skillRead == id {
                skillRead = nil
                _ = try? send(.skill_close(EventSkillClose(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString)))
            }
        }
        do {
            try send(.skill_open(EventSkillOpen(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: target.workspaceID,
                                                thread_id: target.threadID, tool_call_id: target.toolCallID, name: target.name)))
            let deadline = ContinuousClock.now.advanced(by: wait)
            repeat {
                try Task.checkCancellation()
                let operations = try JSONDecoder().decode(OperationsQuery.self, from: query("operations"))
                if let op = operations.data?.items.first(where: { $0.intent_id == id }), op.state != "pending" {
                    guard op.state == "succeeded" else { return .problem(.skill(op.error?.code)) }
                    let view = try JSONDecoder().decode(OpenedSkillQuery.self, from: query("opened_skill"))
                    guard let skill = view.data?.skill, skill.workspace_id == target.workspaceID, skill.thread_id == target.threadID,
                          skill.tool_call_id == target.toolCallID, skill.name == target.name,
                          let content = skill.content else { return .problem(.skill(nil)) }
                    return .bytes(Data(content.utf8))
                }
                try await Task.sleep(for: .milliseconds(100))
            } while ContinuousClock.now < deadline
            // The core keeps a read waiting while the computer can't be reached.
            let hosts = try JSONDecoder().decode(HostsQuery.self, from: query("hosts"))
            return .problem(.skill(hosts.data?.items.first?.phase == "ready" ? "timeout" : "offline"))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .problem(.skill(nil))
        }
    }
}
