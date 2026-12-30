import SwiftUI

private let subagentBottomID = "subagent-transcript-bottom"

/// Read-only transcript view for a provider subagent (Claude Agent/Task, Codex collab agent,
/// OpenCode task, ACP/Muse/Pi subagent cards). Pushed onto `ContentStack` in both narrow phone
/// and iPad split/triple layouts; Back or edge-swipe returns to the exact scroll position in
/// the parent chat.
struct SubagentScreen: View {
    let browse: BrowseModel
    let workspaceID: String
    let threadID: String
    let refs: [String]
    var onHosts: () -> Void = {}

    @State private var model: TranscriptModel?
    @State private var view: ChatSubagentView?
    @State private var follow = true
    @State private var find = LocalChatFind()
    @State private var findFocus = 0
    @Environment(\.chatFindCovered) private var findCovered

    private var projectedFind: ChatFind? { findCovered ? nil : find.view(view?.rows ?? []) }
    /// A skill opened from its chip.
    @State private var skill: ViewerRequest?
    @Environment(\.openRoute) private var openRoute
    @Environment(\.routeHost) private var routeHost
    @Environment(\.openHostRoute) private var openHostRoute
    @Environment(\.openLinkedChat) private var openLinkedChat
    @Environment(\.openCompanionDirect) private var openCompanionDirect
    @Environment(\.openCompanionSkill) private var openCompanionSkill
    @Environment(\.companionEntry) private var companionEntry
    @Environment(\.adaptive) private var adaptive
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var title: String {
        if let name = view?.title, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return "Subagent"
    }

    private var running: Bool { view?.running == true }
    private var status: String { view?.status ?? "unknown" }
    private var statusLabel: String { view?.status_label ?? (running ? "Running" : "Done") }

    private var items: [TranscriptItem] {
        guard let sub = view, sub.found else { return [] }
        let parentSummary = model?.thread?.thread ?? ThreadSummary(
            workspace_id: workspaceID,
            thread_id: threadID,
            title: sub.title,
            provider: "",
            model: "",
            cwd: "",
            open: false,
            archived: false,
            last_activity_at_ms: 0,
            status: sub.running ? "running" : "idle",
            history_bucket: ""
        )
        let synthetic = ChatThreadView(
            thread: parentSummary,
            rows: sub.rows,
            page: ChatPage(has_older: false, cursor: nil, loading: false),
            turn: sub.running ? model?.thread?.turn : nil,
            approval: nil,
            usage: nil,
            stale: model?.thread?.stale == true,
            error: nil
        )
        return transcriptItems(synthetic)
    }

    /// Changes whenever the parent thread's transcript or turn updates, triggering a fresh
    /// `subagent:` projection query for live streaming updates.
    private var refreshKey: String {
        let count = model?.thread?.rows.count ?? 0
        let lastID = model?.thread?.rows.last?.id ?? ""
        let lastBodyLen = model?.thread?.rows.last?.body.count ?? 0
        let turnSeq = model?.thread?.turn?.after_seq ?? ""
        let turnStatus = model?.thread?.turn?.status ?? ""
        return "\(count):\(lastID):\(lastBodyLen):\(turnSeq):\(turnStatus):\(refs.joined(separator: "/"))"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let projection = projectedFind {
                ChatFindBar(find: projection, focusRequest: findFocus, update: { find.update($0, $1, $2) },
                            step: { find.step($0, rows: view?.rows ?? []) }, close: { find.close() })
            }
            content
            readOnlyBanner
        }
        .background(VerdeTheme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ChatFindButton { find.open(); findFocus += 1 }.disabled(view?.found != true || findCovered)
            }
            ToolbarItem(placement: .principal) {
                VStack(alignment: .center, spacing: 2) {
                    Text(title)
                        .font(VerdeTheme.ui(15, bold: true))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    HStack(spacing: 6) {
                        Text("Subagent")
                            .font(VerdeTheme.ui(11, bold: true))
                            .foregroundStyle(VerdeTheme.accent)
                        SubagentStatusBadge(status: status, label: statusLabel, running: running)
                    }
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .accessibleSheet(item: $skill) { request in
            FileViewer(browse: request.hostID.map { browse.pinned($0) } ?? browse, workspaceID: request.workspaceID ?? workspaceID,
                       citation: request.citation, hostLabel: request.hostLabel, skill: request.skill)
        }
        .onAppear {
            if model == nil || model?.closed == true {
                let next = TranscriptModel(browse: browse, workspaceID: workspaceID, threadID: threadID, cardView: refs)
                model = next
                next.start()
            }
            model?.setVisible(true)
        }
        .onChange(of: findCovered) { _, covered in if covered { find.close() } }
        .onDisappear {
            find.close()
            model?.setVisible(false)
        }
        .task(id: refreshKey) {
            await refresh()
        }
    }

    @ViewBuilder
    private var content: some View {
        if let view, let model {
            if !view.found {
                VStack {
                    Spacer()
                    Text("Subagent transcript is not available.")
                        .font(VerdeTheme.ui(14))
                        .foregroundStyle(VerdeTheme.muted)
                        .padding(24)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let rendered = items
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(rendered) { item in
                                TranscriptRow(item: item, model: model, turnStartedAt: running ? model.thread?.turn?.started_at_ms : nil)
                                    .frame(maxWidth: transcriptRowCap(item, tier: adaptive.tier) ?? .infinity, alignment: .leading)
                                    .frame(maxWidth: .infinity)
                                    .id(item.id)
                                let skills = skillUseChips(item, workspaceID: workspaceID, threadID: threadID)
                                if !skills.isEmpty {
                                    SkillUseChips(chips: skills)
                                        .frame(maxWidth: transcriptRowCap(item, tier: adaptive.tier) ?? .infinity, alignment: .leading)
                                        .frame(maxWidth: .infinity)
                                }
                            }
                            Color.clear.frame(height: 1).id(subagentBottomID)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                    .environment(\.transcriptFind, projectedFind)
                    .onChange(of: chatFindItemID(projectedFind?.active_message_id, in: rendered).map { "\($0)#\(projectedFind?.active_occurrence_index ?? 0)#\(projectedFind?.query ?? "")" }) { _, _ in
                        guard let item = chatFindItemID(projectedFind?.active_message_id, in: rendered) else { return }
                        follow = false
                        proxy.scrollTo(item, anchor: .center)
                    }
                    .environment(\.openSkillUse, { target in
                        openSkillUse(target, hostID: browse.hostID, companion: openCompanionSkill) { skill = $0 }
                    })
                    .environment(\.openSubagent, { nestedRef in
                        openRoute(.subagent(workspace: workspaceID, thread: threadID, refs: refs + [nestedRef]))
                    })
                    .environment(\.openURL, OpenURLAction { url in
                        if url.scheme == mentionScheme {
                            if let ref = mention(from: url) {
                                openMentionNavigation(
                                    ref,
                                    browse: browse,
                                    routeHost: routeHost,
                                    roster: companionEntry?.roster,
                                    openCompanionDirect: openCompanionDirect,
                                    openHostRoute: openHostRoute,
                                    openLinkedChat: openLinkedChat,
                                    openRoute: openRoute
                                )
                            }
                            return .handled
                        }
                        return safeLinkUrl(url.absoluteString) != nil ? .systemAction : .discarded
                    })
                    .onChange(of: rendered.last?.id) { _, _ in
                        if follow && running {
                            if reducedMotion || AppearanceSettings.shared.reducedMotion {
                                proxy.scrollTo(subagentBottomID, anchor: .bottom)
                            } else {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    proxy.scrollTo(subagentBottomID, anchor: .bottom)
                                }
                            }
                        }
                    }
                    .onChange(of: view.rows.last?.body.count ?? 0) { _, _ in
                        if follow && running {
                            proxy.scrollTo(subagentBottomID, anchor: .bottom)
                        }
                    }
                }
            }
        } else {
            VStack {
                Spacer()
                ProgressView()
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var readOnlyBanner: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Read-only subagent")
                .font(VerdeTheme.ui(13, bold: true))
                .foregroundStyle(VerdeTheme.text)
            Text("Continue the work in the parent chat.")
                .font(VerdeTheme.ui(12))
                .foregroundStyle(VerdeTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(VerdeTheme.accent.opacity(0.06))
        .overlay(alignment: .top) {
            Divider().overlay(VerdeTheme.accent.opacity(0.22))
        }
    }

    private func refresh() async {
        guard let model else { return }
        if let next = await model.querySubagent(refs: refs) {
            view = next
        }
    }
}

struct SubagentStatusBadge: View {
    let status: String
    let label: String
    let running: Bool

    private var tint: Color {
        if running { return VerdeTheme.accent }
        if status == "failed" { return VerdeTheme.danger }
        if status == "aborted" || status == "unknown" { return VerdeTheme.muted }
        return VerdeTheme.accent
    }

    var body: some View {
        HStack(spacing: 4) {
            if running {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
            }
            Text(label)
                .font(VerdeTheme.ui(11, bold: true))
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Status: \(label)")
    }
}
