import SwiftUI

struct AgentAvatar {
    let id: String
    let provider: String?
    let warning: Bool
}

struct AgentSignature: Equatable {
    let ids: [String]
    let approvals: UInt32

    func covers(_ next: Self) -> Bool {
        approvals >= next.approvals && Set(ids).isSuperset(of: next.ids)
    }
}

extension ChatOrchestration {
    func avatars(_ provider: String?) -> [AgentAvatar] {
        let active = links.filter { $0.needs_you } + links.filter { !$0.needs_you && $0.status == "running" }
        return active.map { AgentAvatar(id: "link:" + $0.link_id, provider: $0.provider, warning: $0.needs_you) }
            + subagents.filter { $0.status == "running" }.map {
                AgentAvatar(id: "row:" + $0.row_id, provider: provider, warning: false)
            }
    }

    func agentLabel(spoken: Bool = false) -> String {
        let count = needs_you ? approval_count : (working_count > 0 ? working_count : waiting_count)
        let noun = spoken ? (count == 1 ? " agent" : " agents") : ""
        let status = needs_you ? (count != 1 ? "need you" : "needs you") : "working"
        return "\(count)\(noun) \(status)"
    }
}

func agentTime(_ ms: Int64) -> String {
    let seconds = max(0, ms) / 1000
    let minutes = seconds / 60
    let prefix = minutes < 60 ? "\(minutes)" : String(format: "%lld:%02lld", minutes / 60, minutes % 60)
    return prefix + String(format: ":%02lld", seconds % 60)
}

@MainActor @Observable private final class AgentDismissals {
    static let shared = AgentDismissals()
    var signatures: [[String]: AgentSignature] = [:]
}

private struct AgentClock<Content: View>: View {
    let turn: ChatTurn
    let content: (String) -> Content
    @State private var observed = Date()

    var body: some View {
        TimelineView(.periodic(from: observed, by: 1)) { context in
            let start = turn.started_at_ms ?? (Int64(observed.timeIntervalSince1970 * 1000) - turn.elapsed_ms)
            content(agentTime(Int64(context.date.timeIntervalSince1970 * 1000) - start))
        }
    }
}

private struct AgentAvatarStack: View {
    let avatars: [AgentAvatar]

    var body: some View {
        if !avatars.isEmpty {
            HStack(spacing: 6) {
                HStack(spacing: -7) {
                    ForEach(avatars.prefix(3), id: \.id) { avatar in
                        ProviderGlyph(provider: avatar.provider, size: 13)
                            .frame(width: 22, height: 22)
                            .background(VerdeTheme.alternate, in: Circle())
                            .overlay(Circle().strokeBorder(avatar.warning ? VerdeTheme.warning : VerdeTheme.accent, lineWidth: 1.5))
                            .background(Circle().fill(VerdeTheme.panel).padding(-2))
                    }
                }
                if avatars.count > 3 {
                    Text("+\(avatars.count - 3)")
                        .foregroundStyle(VerdeTheme.muted)
                }
            }
        }
    }
}

struct AgentsWaitingBar: View {
    let agents: ChatOrchestration
    let view: ChatThreadView?
    let open: () -> Void
    private enum Control { case show, dismiss }
    @FocusState private var focus: Control?
    private var key: [String] { [view?.thread.workspace_id ?? "", view?.thread.thread_id ?? ""] }

    var body: some View {
        let avatars = agents.avatars(view?.thread.provider)
        let signature = AgentSignature(ids: avatars.map(\.id).sorted(), approvals: agents.approval_count)
        let store = AgentDismissals.shared
        let hidden = store.signatures[key]?.covers(signature) == true
        ZStack {
            if agents.waiting_count > 0 && !hidden {
                HStack(spacing: 0) {
                    if let turn = view?.turn, activeTurn(turn.status) {
                        AgentClock(turn: turn) { time in show(avatars, time) }
                            .id(turn.turn_id)
                    } else {
                        show(avatars, nil)
                    }
                    Rectangle().fill(VerdeTheme.border).frame(width: 1, height: 16)
                    Button { store.signatures[key] = signature } label: {
                        Image(systemName: "xmark").font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VerdeTheme.subtle).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Dismiss agents").accessibilityIdentifier("agents-bar-action")
                    .focused($focus, equals: .dismiss)
                    .overlay(Capsule().stroke(VerdeTheme.accent, lineWidth: focus == .dismiss ? 2 : 0))
                    .onKeyPress(keys: [.return, .space]) { _ in store.signatures[key] = signature; return .handled }
                    .layoutPriority(2)
                }
                .buttonStyle(.plain)
                .background {
                    Capsule().fill(VerdeTheme.panel).overlay(Capsule().strokeBorder(VerdeTheme.border)).padding(.vertical, 2)
                }
                .padding(.vertical, 2).padding(.horizontal, 8).frame(maxWidth: .infinity)
            }
        }
        .onChange(of: signature, initial: true) {
            if store.signatures[key] != nil {
                store.signatures[key] = hidden && agents.waiting_count > 0 ? signature : nil
            }
        }
    }

    private func show(_ avatars: [AgentAvatar], _ time: String?) -> some View {
        let description = agents.agentLabel(spoken: true) + (time.map { ", " + $0 } ?? "")
            + (agents.needs_you ? ". Review agents" : ". Show agents")
        return Button(action: open) {
            HStack(spacing: 6) {
                AgentAvatarStack(avatars: avatars)
                Text(agents.agentLabel()).font(VerdeTheme.ui(13).weight(.semibold))
                    .foregroundStyle(agents.needs_you ? VerdeTheme.warning : VerdeTheme.text)
                    .accessibilityIdentifier("agents-bar-title").layoutPriority(1)
                if let time { Text(time).monospacedDigit().foregroundStyle(VerdeTheme.subtle) }
            }
            .font(VerdeTheme.ui(12)).lineLimit(1).padding(.horizontal, 10)
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(description).focused($focus, equals: .show)
        .overlay(Capsule().stroke(VerdeTheme.accent, lineWidth: focus == .show ? 2 : 0))
        .onKeyPress(keys: [.return, .space]) { _ in open(); return .handled }
    }
}

struct AgentsPanel: View {
    let agents: ChatOrchestration?
    let close: () -> Void
    let open: (ChatLinkedAgent) -> Void
    var workspaces: [Workspace] = []
    var provider: String? = nil
    var openSubagent: ((ChatSubagent) -> Void)? = nil
    var retry: () -> Void = {}
    var body: some View {
        let links = agents?.links ?? []
        let subagents = agents?.subagents ?? []
        VStack(spacing: 0) {
            HStack {
                Text("Agents").font(.headline)
                Spacer()
                BarButton("Close agents", action: close)
                    .keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if agents?.error != nil {
                        HStack {
                            Text("Couldn't refresh agents.").textSelection(.enabled)
                            Spacer()
                            Button("Retry", action: retry).buttonStyle(.borderless).frame(minHeight: 44)
                        }.padding(.horizontal, 12)
                    }
                    if links.isEmpty && subagents.isEmpty, let placeholder = agentsPlaceholder(agents) {
                        Text(placeholder)
                            .textSelection(.enabled).padding(12)
                    }
                    ForEach(links, id: \.link_id) { agent in
                        Button { open(agent) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    ProviderGlyph(provider: agent.provider)
                                    Text(agent.title).font(VerdeTheme.ui(14, bold: true)).foregroundStyle(VerdeTheme.text)
                                }
                                Text(agent.status_label).font(VerdeTheme.ui(12))
                                    .foregroundStyle(agent.needs_you ? VerdeTheme.warning : agent.status == "failed" ? VerdeTheme.danger : ["idle", "aborted", "interrupted"].contains(agent.status) ? VerdeTheme.muted : VerdeTheme.accent)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(VerdeTheme.alternate, in: Capsule())
                                Text([agent.provider, agent.model].filter { !$0.isEmpty }.joined(separator: " · "))
                                let workspace = workspaces.first { $0.workspace_id == agent.workspace_id }?.label
                                Text(agent.host?.placeLabel ?? workspace ?? agent.workspace_id)
                                if agent.updated_at_ms > 0 {
                                    Text(agoLabel(agent.updated_at_ms, Int64(Date().timeIntervalSince1970 * 1000)))
                                }
                            }.font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(12)
                        }.buttonStyle(.plain)
                            .accessibilityLabel("\(agent.title), \(agent.status_label), \(agent.provider)")
                            .accessibilityHint("Opens child chat. Back returns to the parent.")
                    }
                    if !subagents.isEmpty {
                        Text(subagentsHeading(provider))
                            .font(VerdeTheme.ui(12, bold: true))
                            .foregroundStyle(VerdeTheme.muted)
                            .padding(.horizontal, 12)
                            .padding(.top, links.isEmpty ? 4 : 12)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(subagents, id: \.row_id) { agent in
                            Button { openSubagent?(agent) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(agent.title)
                                        .font(VerdeTheme.ui(14, bold: true))
                                        .foregroundStyle(VerdeTheme.text)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(agent.status_label).font(VerdeTheme.ui(12))
                                        .foregroundStyle(agent.status == "failed" ? VerdeTheme.danger : ["aborted", "unknown"].contains(agent.status) ? VerdeTheme.muted : VerdeTheme.accent)
                                        .padding(.horizontal, 8).padding(.vertical, 4)
                                        .background(VerdeTheme.alternate, in: Capsule())
                                    if let updated = agent.updated_at_ms, updated > 0 {
                                        Text(agoLabel(updated, Int64(Date().timeIntervalSince1970 * 1000)))
                                    }
                                }.font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(12)
                            }.buttonStyle(.plain)
                                .accessibilityLabel("\(agent.title), \(agent.status_label)")
                                .accessibilityHint("Opens subagent transcript. Back returns to the parent.")
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.background(VerdeTheme.panel)
    }
}

/// What an empty panel says; nothing when the first request failed, since the error says it.
func agentsPlaceholder(_ agents: ChatOrchestration?) -> String? {
    guard let agents, agents.loaded else { return agents?.error == nil ? "Loading agents…" : nil }
    return "No agents yet. Linked chats and subagents will appear here."
}

func subagentsHeading(_ provider: String?) -> String {
    guard let id = provider, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Subagents" }
    return "\(providerDisplayName(id)) subagents"
}

// MARK: - Companion crew strip

/// Whether the slim crew strip above the companion composer should be visible.
func shouldShowCompanionCrewStrip(_ summary: CompanionCrewSummary) -> Bool {
    summary.active_count > 0
}

/// Primary label shown inside the companion crew strip. Uses `client_core`'s preformatted label
/// with a plain fallback if empty while active.
func crewStripLabel(_ summary: CompanionCrewSummary) -> String {
    let trimmed = summary.label.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    guard summary.active_count > 0 else { return "" }
    if summary.needs_you_count > 0 {
        let count = summary.needs_you_count
        return count == 1 ? "1 crew needs you" : "\(count) crews need you"
    }
    let count = summary.active_count
    return count == 1 ? "1 crew working" : "\(count) crews working"
}

/// Active crew avatars for the stacked capsule, needs-you first (warning border), then blocked/running (accent border).
func crewStripAvatars(_ links: [CrewLink]) -> [AgentAvatar] {
    let visible = links.filter { !$0.hidden }
    let ordered = visible.filter { $0.isNeedsYou } + visible.filter { !$0.isNeedsYou && $0.isActive }
    return ordered.map { link in
        AgentAvatar(
            id: "crew:" + link.id,
            provider: link.provider.isEmpty ? nil : link.provider,
            warning: link.isNeedsYou
        )
    }
}

/// Visible crew rows sorted for the expandable crew list: needs-you, blocked, working, failed, done, then newest first.
func crewStripRows(_ links: [CrewLink]) -> [CrewLink] {
    func rank(_ link: CrewLink) -> Int {
        if link.isNeedsYou { return 0 }
        if link.status == "blocked" { return 1 }
        if ["running", "sending", "accepted"].contains(link.status) { return 2 }
        if link.status == "failed" { return 3 }
        if link.status == "completed" { return 4 }
        return 5
    }
    return links
        .filter { !$0.hidden && !$0.local_thread_id.isEmpty }
        .sorted { lhs, rhs in
            let rl = rank(lhs)
            let rr = rank(rhs)
            if rl != rr { return rl < rr }
            if lhs.updated_at_ms != rhs.updated_at_ms { return lhs.updated_at_ms > rhs.updated_at_ms }
            return lhs.id < rhs.id
        }
}

/// Status pill color matching `AgentsPanel` conventions.
func crewStatusColor(status: String, needsYou: Bool) -> Color {
    if needsYou || status == "waiting_approval" || status == "blocked" { return VerdeTheme.warning }
    if status == "failed" { return VerdeTheme.danger }
    if ["running", "sending", "accepted"].contains(status) { return VerdeTheme.accent }
    return VerdeTheme.muted
}

/// Elapsed live timer (`M:SS` / `H:MM:SS`) when active with `started_at_ms > 0`, falling back to `agoLabel`.
func crewTimeText(active: Bool, startedAtMs: Int64, updatedAtMs: Int64, nowMs: Int64) -> String? {
    if active && startedAtMs > 0 {
        return agentTime(max(0, nowMs - startedAtMs))
    }
    if updatedAtMs > 0 {
        return agoLabel(updatedAtMs, nowMs)
    }
    return nil
}

/// Slim, always-visible crew strip shown above the companion composer while crews are active.
/// Reuses `AgentsWaitingBar` capsule styling and expands to a compact crew list matching `AgentsPanel`.
struct CompanionCrewBar: View {
    let summary: CompanionCrewSummary
    let links: [CrewLink]
    let open: (CrewLink) -> Void

    private enum FocusTarget: Hashable { case toggle, close, row(String) }
    @State private var expanded = false
    @FocusState private var focus: FocusTarget?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool {
        systemReduceMotion || AppearanceSettings.shared.reducedMotion
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            expanded.toggle()
        }
    }

    private func collapse() {
        guard expanded else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            expanded = false
        }
    }

    var body: some View {
        let visible = shouldShowCompanionCrewStrip(summary)
        let avatars = crewStripAvatars(links)
        let rows = crewStripRows(links)
        let label = crewStripLabel(summary)
        VStack(spacing: 4) {
            if visible {
                HStack(spacing: 0) {
                    Button(action: toggle) {
                        HStack(spacing: 6) {
                            AgentAvatarStack(avatars: avatars)
                            Text(label)
                                .font(VerdeTheme.ui(13).weight(.semibold))
                                .foregroundStyle(summary.needs_you_count > 0 ? VerdeTheme.warning : VerdeTheme.text)
                                .accessibilityIdentifier("companion-crew-bar-title")
                                .layoutPriority(1)
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(VerdeTheme.subtle)
                                .accessibilityHidden(true)
                        }
                        .font(VerdeTheme.ui(12))
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect()
                    .focused($focus, equals: .toggle)
                    .overlay(Capsule().stroke(VerdeTheme.accent, lineWidth: focus == .toggle ? 2 : 0))
                    .onKeyPress(keys: [.return, .space]) { _ in toggle(); return .handled }
                    .onKeyPress(keys: [.escape]) { _ in
                        guard expanded else { return .ignored }
                        collapse()
                        return .handled
                    }
                    .accessibilityLabel(label)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    .accessibilityHint(expanded ? "Hides active crews." : "Shows active crews.")
                    .accessibilityIdentifier("companion-crew-bar")
                }
                .background {
                    Capsule()
                        .fill(VerdeTheme.panel)
                        .overlay(Capsule().strokeBorder(VerdeTheme.border))
                        .padding(.vertical, 2)
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)

                if expanded {
                    expandedList(rows)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
        }
        .onChange(of: summary.active_count == 0) { _, empty in
            if empty && expanded { expanded = false }
        }
    }

    private func expandedList(_ rows: [CrewLink]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Crew")
                    .font(VerdeTheme.ui(12, bold: true))
                    .foregroundStyle(VerdeTheme.muted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Button(action: collapse) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VerdeTheme.subtle)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect()
                .focused($focus, equals: .close)
                .overlay(Circle().stroke(VerdeTheme.accent, lineWidth: focus == .close ? 2 : 0))
                .keyboardShortcut(.cancelAction)
                .onKeyPress(keys: [.return, .space]) { _ in collapse(); return .handled }
                .accessibilityLabel("Collapse crews")
                .accessibilityIdentifier("companion-crew-collapse")
            }
            .padding(.leading, 12)
            .padding(.trailing, 2)
            Divider().overlay(VerdeTheme.border)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let nowMs = Int64(context.date.timeIntervalSince1970 * 1000)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if rows.isEmpty {
                            Text("Loading crews…")
                                .font(VerdeTheme.ui(12))
                                .foregroundStyle(VerdeTheme.muted)
                                .padding(12)
                        } else {
                            ForEach(rows) { link in
                                crewRow(link, nowMs: nowMs)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 220)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(VerdeTheme.border))
        .onKeyPress(keys: [.escape]) { _ in collapse(); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-crew-list")
    }

    private func crewRow(_ link: CrewLink, nowMs: Int64) -> some View {
        let statusLabel = link.displayStatusLabel
        let statusColor = crewStatusColor(status: link.status, needsYou: link.needs_you)
        let timeText = crewTimeText(active: link.isActive, startedAtMs: link.started_at_ms, updatedAtMs: link.updated_at_ms, nowMs: nowMs)
        let providerName = link.provider.isEmpty ? nil : providerDisplayName(link.provider)
        let spoken = [link.displayTitle, link.host?.placeLabel, statusLabel, providerName, timeText].compactMap { $0 }.joined(separator: ", ")
        return Button {
            collapse()
            open(link)
        } label: {
            HStack(spacing: 8) {
                ProviderGlyph(provider: link.provider.isEmpty ? nil : link.provider, size: 15)
                Text(link.displayTitle)
                    .font(VerdeTheme.ui(14, bold: true))
                    .foregroundStyle(VerdeTheme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let host = link.host {
                    Text(host.placeLabel)
                        .font(VerdeTheme.ui(12))
                        .foregroundStyle(VerdeTheme.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Text(statusLabel)
                    .font(VerdeTheme.ui(12))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(VerdeTheme.alternate, in: Capsule())
                    .layoutPriority(1)
                if let timeText {
                    Text(timeText)
                        .font(VerdeTheme.ui(12))
                        .monospacedDigit()
                        .foregroundStyle(VerdeTheme.subtle)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect()
        .focused($focus, equals: .row(link.id))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(VerdeTheme.accent, lineWidth: focus == .row(link.id) ? 2 : 0))
        .onKeyPress(keys: [.return, .space]) { _ in
            collapse()
            open(link)
            return .handled
        }
        .accessibilityLabel(spoken)
        .accessibilityHint("Opens crew chat.")
        .accessibilityIdentifier("companion-crew-row-\(link.id)")
    }
}

private struct AgentsPanelVisibilityKey: EnvironmentKey {
    static let defaultValue: (Bool) -> Void = { _ in }
}
extension EnvironmentValues {
    var agentsPanelVisibility: (Bool) -> Void {
        get { self[AgentsPanelVisibilityKey.self] }
        set { self[AgentsPanelVisibilityKey.self] = newValue }
    }
}
