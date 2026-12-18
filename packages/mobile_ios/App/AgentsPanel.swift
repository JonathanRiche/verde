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
                if !avatars.isEmpty {
                    HStack(spacing: -7) {
                        ForEach(avatars.prefix(3), id: \.id) { avatar in
                            ProviderGlyph(provider: avatar.provider, size: 13)
                                .frame(width: 22, height: 22).background(VerdeTheme.alternate, in: Circle())
                                .overlay(Circle().strokeBorder(avatar.warning ? VerdeTheme.warning : VerdeTheme.accent, lineWidth: 1.5))
                                .background(Circle().fill(VerdeTheme.panel).padding(-2))
                        }
                    }
                }
                if avatars.count > 3 { Text("+\(avatars.count - 3)").foregroundStyle(VerdeTheme.muted) }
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
                        Text("Couldn't refresh agents. Reconnect to try again.").textSelection(.enabled)
                    }
                    if links.isEmpty && subagents.isEmpty {
                        Text(agents?.loaded != true ? "Loading agents…" : "No agents yet. Linked chats and subagents will appear here.")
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
                                Text(workspaces.first { $0.workspace_id == agent.workspace_id }?.label ?? agent.workspace_id)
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

func subagentsHeading(_ provider: String?) -> String {
    guard let id = provider, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Subagents" }
    return "\(providerDisplayName(id)) subagents"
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
