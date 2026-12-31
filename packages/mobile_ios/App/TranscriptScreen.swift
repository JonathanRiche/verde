import SwiftUI
import UIKit

private func nowMs(_ date: Date = Date()) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

/// How close (in items) to the oldest loaded row before the next page is requested.
private let prefetchItems = 5
/// Distance from the bottom (points) that still counts as "reading the latest".
private let bottomSlack: CGFloat = 48
private let bottomID = "transcript-bottom"
private let headerID = "transcript-page-header"

/// D-06 transcript for one chat thread of the selected host. Bottom slot is the stop bar until the
/// I-06 composer. Message text is never logged.
struct TranscriptScreen: View {
    let browse: BrowseModel
    let workspaceID: String
    let threadID: String
    var onHosts: () -> Void = {}

    @State private var model: TranscriptModel?
    @State private var agentsOpen = false
    @Environment(\.agentsPanelVisibility) private var setAgentsPanelVisible
    @Environment(\.agentsPanelCloseToken) private var agentsPanelCloseToken
    @Environment(\.openRoute) private var openRoute
    @Environment(\.openLinkedChat) private var openLinkedChat
    @State private var git: GitChangesModel?
    @Environment(\.adaptive) private var adaptive
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.companionEntry) private var companionEntry
    @Environment(\.sidebarToggle) private var sidebarToggle
    @Environment(\.needsYouLauncher) private var needsYouLauncher

    /// The companion after Back; nil when there is none to show, so the title takes its place.
    private var companionButton: CompanionHeaderButton? {
        let button = CompanionHeaderButton(workspace: workspaceID, thread: threadID)
        return button.isShown(companionEntry, adaptive: adaptive) ? button : nil
    }

    /// iOS 26 adds 14 points of glass around a bar label, which keeps the button at its 50 points.
    private var agentsLabelWidth: CGFloat {
        if #available(iOS 26.0, *) { return 36 }
        return 44
    }

    /// The Agents symbol as the system drew it in its own bar button: 17 points, a step heavier on
    /// iOS 26. Without this it takes the app's 15-point text font and text colour. The bar already sets
    /// a larger image scale, so none is set here.
    private var agentsSymbol: some View {
        var weight = Font.Weight.regular
        if #available(iOS 26.0, *) { weight = .medium }
        return Image(systemName: "person.2").font(.system(size: 17, weight: weight)).foregroundStyle(VerdeTheme.accent)
    }

    /// "workspace · Device": the device that owns this chat (the route's host).
    private var chatPlace: String? {
        let workspace: String? = browse.state.workspaces?.items.first { $0.workspace_id == workspaceID }?.label
        return chatPlaceLabel(workspace: workspace, device: browse.hostLabel)
    }

    private var fallbackTitle: String? {
        browse.state.workspaces?.items.first { $0.workspace_id == workspaceID }?.threads.first { $0.thread_id == threadID }?.title
    }

    var body: some View {
        let _ = RenderProbe.hit("TranscriptScreen")
        VStack(spacing: 0) {
            // R2.3: a chat a companion started names it and leads back to it.
            CompanionStartedByBar(workspaceID: workspaceID, threadID: threadID, browse: browse)
            if let model {
                HStack(spacing: 0) {
                    TranscriptBody(model: model, browse: browse, onHosts: onHosts, onAgents: { agentsOpen = true })
                        .environment(\.openSubagent, { ref in
                            openRoute(.subagent(workspace: workspaceID, thread: threadID, refs: [ref]))
                        })
                    if agentsOpen && adaptive.tier.docked {
                        agentsPanel.frame(width: 280)
                    }
                }
            } else {
                Spacer()
            }
        }
        .accessibleSheet(isPresented: Binding(get: { agentsOpen && !adaptive.tier.docked }, set: { agentsOpen = $0 })) {
            agentsPanel.presentationDetents([.medium, .large])
        }
        .environment(\.gitChangesModel, git)
        .background {
            if !adaptive.inlineGit { GitChatControls(browse: browse, workspace: workspaceID, thread: threadID, model: git) }
        }
        .overlay(alignment: .bottom) { if let git, !git.sheet, !git.prSheet { GitActionToastCard(model: git) } }
        .task(id: browse.hostID) {
            let next = GitChangesModel(browse: browse, workspace: workspaceID, thread: threadID)
            git = next; await next.start()
        }
        .background(VerdeTheme.background)
        .navigationTitle(model?.thread?.thread.title ?? fallbackTitle ?? "Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ChatLeadingToolbar(toggle: adaptive.tier.docked ? sidebarToggle : nil, face: companionButton)
            NeedsYouToolbar(shown: needsYouLauncher != nil && !adaptive.slotVisible)
            ToolbarItem(placement: .topBarTrailing) {
                // A sized label like the other bar buttons, so SwiftUI draws and names it. As a plain
                // title + symbol, iOS 26 made its own bar button, which was called "person.2" when
                // accessibility came on after the bar was built.
                Button { agentsOpen.toggle() } label: {
                    agentsSymbol.frame(minWidth: agentsLabelWidth, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Show linked agents")
            }
            // S10: [back] [sidebar] [companion] title … [Needs you] [Agents] [⋯]. Only wide windows add the Commit button;
            // phones reach Git through ⋯ and keep its sheets mounted in the background.
            if adaptive.inlineGit {
                ToolbarItem(placement: .topBarTrailing) { GitChatControls(browse: browse, workspace: workspaceID, thread: threadID, model: git) }
            }
            if let model {
                ToolbarItem(placement: .topBarTrailing) {
                    ChatFindButton(open: model.openFind).disabled(model.thread == nil)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                ManageContainer(browse: browse) { manage in ThreadActions(workspace: workspaceID, thread: threadID, title: model?.thread?.thread.title ?? fallbackTitle ?? "Chat", manage: manage, git: git) }
            }
            if let summary = model?.thread?.thread {
                ToolbarItem(placement: .principal) {
                    // S37: the title takes the bar's whole middle; the provider glyph moves to the
                    // subtitle line and the title shrinks a little before it truncates.
                    // S43: at larger text the title gets the bar's two lines (the provider line steps
                    // aside) and only truncates when even that can't fit.
                    let roomy = dynamicTypeSize <= .large
                    // Beside the companion the title starts next to it, as the companion's name does.
                    let beside = companionButton != nil
                    VStack(alignment: beside ? .leading : .center, spacing: 0) {
                        Text(summary.title.isEmpty ? "Chat" : summary.title).font(VerdeTheme.ui(15, bold: true))
                            .lineLimit(roomy ? 1 : 2).minimumScaleFactor(0.8).multilineTextAlignment(beside ? .leading : .center)
                        if roomy {
                            HStack(spacing: 4) {
                                ProviderGlyph(provider: summary.provider, size: 12)
                                // Navigation v2: the chat's place, "verde · SLS" (the provider glyph stays).
                                Text(chatPlace ?? rowSubtitle([providerDisplayName(summary.provider), summary.model]) ?? "")
                                    .font(VerdeTheme.ui(12)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: beside ? .leading : .center)
                    .accessibilityElement(children: .combine)
                }
            } else if let place = chatPlace, dynamicTypeSize <= .large {
                // Still loading, or its device is offline with nothing cached: the place shows anyway.
                ToolbarItem(placement: .principal) {
                    let beside = companionButton != nil
                    VStack(alignment: beside ? .leading : .center, spacing: 0) {
                        Text(fallbackTitle ?? "Chat").font(VerdeTheme.ui(15, bold: true)).lineLimit(1).minimumScaleFactor(0.8)
                        Text(place).font(VerdeTheme.ui(12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: beside ? .leading : .center)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            if model == nil || model?.closed == true {
                let next = TranscriptModel(browse: browse, workspaceID: workspaceID, threadID: threadID)
                model = next
                next.start()
            }
            model?.setVisible(true)
            takeHandoffs()
        }
        // A notification for this chat while it is already on screen.
        .onReceive(NotificationCenter.default.publisher(for: .verdeChatHandoff)) { _ in takeHandoffs() }
        // Focus is released after a short delay (or by the model's owner check once it is gone),
        // so a quick return to this chat doesn't churn the core's focus slot.
        .onChange(of: agentsOpen) { _, open in setAgentsPanelVisible(open && adaptive.tier.docked) }
        .onChange(of: adaptive.tier) { _, tier in setAgentsPanelVisible(agentsOpen && tier.docked) }
        .onChange(of: agentsPanelCloseToken) { _, _ in if agentsOpen { agentsOpen = false } }
        .onDisappear { model?.setVisible(false); setAgentsPanelVisible(false) }
    }
}

extension TranscriptScreen {
    private var agentsPanel: some View {
        AgentsPanel(agents: model?.thread?.orchestration, close: { agentsOpen = false }, open: { agent in
            agentsOpen = false
            let route = BrowseRoute.thread(workspace: agent.workspace_id, thread: agent.local_thread_id)
            if let host = agent.host, let openLinkedChat, let hostID = browse.hostID { openLinkedChat(host, hostID, route) } else { openRoute(route) }
        }, workspaces: browse.state.workspaces?.items ?? [], provider: model?.thread?.thread.provider, openSubagent: { agent in
            agentsOpen = false
            openRoute(.subagent(workspace: workspaceID, thread: threadID, refs: [subagentRef(agent)]))
        }, retry: { model?.retry() })
    }

    /// "Ask agent" selections (file/diff viewers) and notification replies arrive as prompts;
    /// notification Approve/Deny as an approval hand-off.
    fileprivate func takeHandoffs() {
        guard let model else { return }
        if let prompt = PromptHandoff.take(host: browse.hostID, workspace: workspaceID, thread: threadID) {
            model.input.ask(prompt)
        }
        // A Changes-view Comment arrives as draft text: appended and focused, never sent.
        if let comment = CommentHandoff.take(host: browse.hostID, workspace: workspaceID, thread: threadID) {
            model.input.appendComment(comment)
        }
        // The share sheet already added to the core's draft; the field shows it by itself.
        if SharedDraftHandoff.take(host: browse.hostID, workspace: workspaceID, thread: threadID) {
            model.input.notice = ComposerModel.addedToDraft
        }
        if let request = ApprovalHandoff.take(host: browse.hostID, workspace: workspaceID, thread: threadID) {
            Task { _ = await model.decideFromNotification(request) }
        }
    }
}

/// Resigns whichever field has the keyboard.
@MainActor func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

private struct CompactChatKey: EnvironmentKey { static let defaultValue = false }
private struct CompanionSpeakerKey: EnvironmentKey { static let defaultValue: String? = nil }

extension EnvironmentValues {
    /// Denser transcript rows (smaller type, tighter spacing, flat tool rows) for the Companion sheet.
    var compactChat: Bool {
        get { self[CompactChatKey.self] }
        set { self[CompactChatKey.self] = newValue }
    }
    /// The companion's name in its own conversation: its replies are spoken as "Sprout", not by
    /// the brain's provider ("Codex").
    var companionSpeaker: String? {
        get { self[CompanionSpeakerKey.self] }
        set { self[CompanionSpeakerKey.self] = newValue }
    }
}

/// Banner, transcript and composer for one thread; also the Companion sheet's conversation.
struct TranscriptBody: View {
    @State private var file: ViewerRequest?
    @State private var ambiguousFile: AmbiguousFileChoice?
    let model: TranscriptModel
    let browse: BrowseModel
    let onHosts: () -> Void
    /// Shown just above the composer.
    var accessory: AnyView? = nil
    /// The Companion sheet's single-row composer.
    var compactComposer: CompactComposer? = nil
    var onAgents: (() -> Void)? = nil
    @Environment(\.chatFindCovered) private var findCovered
    @Environment(\.adaptive) private var adaptive
    @Environment(\.routeHost) private var routeHost
    @Environment(\.openRoute) private var openRoute
    @Environment(\.openHostRoute) private var openHostRoute
    @Environment(\.openLinkedChat) private var openLinkedChat
    @Environment(\.openCompanionDirect) private var openCompanionDirect
    @Environment(\.openCompanionSkill) private var openCompanionSkill
    @Environment(\.companionEntry) private var companionEntry

    var body: some View {
        GeometryReader { geometry in
            let _ = RenderProbe.hit("TranscriptBody")
            let state = model.state
            let retryAll = {
                Task { await browse.refresh() }
                model.retry()
            }
            VStack(spacing: 0) {
                if !findCovered, let find = model.thread?.find, find.active {
                    ChatFindBar(find: find, focusRequest: model.findFocus, update: model.queryFind,
                                step: model.stepFind, close: model.closeFind)
                }
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    TranscriptBannerSlot(model: model, date: context.date, slim: false, retry: retryAll, hosts: onHosts)
                }
                if let offline = transcriptOfflineLine(state) {
                    OfflineStrip(text: offline, retry: retryAll)
                }
                ZStack {
                    if !model.questions.cards.contains(where: \.open), let placeholder = transcriptPlaceholder(state) {
                        PlaceholderView(kind: placeholder, retry: retryAll)
                    } else {
                        TranscriptList(model: model, page: state.thread?.page, approval: state.thread?.approval, turn: state.turn,
                                       background: state.thread?.background_tasks ?? [], find: findCovered ? nil : state.thread?.find)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: findCovered, initial: true) { _, covered in
                    if covered { model.closeFind() }
                }
                .onDisappear { model.closeFind() }
                .background {
                    if compactComposer != nil { Color.clear.liveTranscriptAnchor() }
                }
                // The quiet reconnect capsule floats over the transcript (its text has no time in it).
                .overlay(alignment: .top) {
                    TranscriptBannerSlot(model: model, date: Date(), slim: true, retry: retryAll, hosts: onHosts)
                }
                if let agents = state.thread?.orchestration, agents.waiting_count > 0, let onAgents {
                    AgentsWaitingBar(agents: agents, view: state.thread, open: onAgents)
                }
                if let turn = state.turn, turn.not_asking, activeTurn(turn.status) {
                    NotAskingBar { model.approvals.askAgain(turnID: turn.turn_id) }
                }
                if let accessory { accessory }
                ChatComposer(model: model.input, turn: ComposerTurn(state), availableHeight: geometry.size.height, availableWidth: geometry.size.width, compact: compactComposer)
                    // Lines up with the transcript's capped text (the card has 8 points of margin).
                    .frame(maxWidth: adaptive.tier.wide && compactComposer == nil ? transcriptTextWidth + 16 : .infinity)
            }
        }
        .background {
            if let session = browse.session {
                QuestionWatcher(session: session, feed: model.questions, workspace: model.workspaceID, thread: model.threadID)
            }
        }
        .environment(\.openViewer, { file = $0 })
        .environment(\.openSkillUse, { target in
            openSkillUse(target, hostID: browse.hostID, companion: openCompanionSkill) { file = $0 }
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
            if url.scheme == citationScheme {
                if let citation = citation(from: url) {
                    switch resolveFileCitation(citation, originHostID: browse.hostID, originWorkspaceID: model.workspaceID, slices: deviceSlices(browse)) {
                    case .direct(let hostID, let ws, let hostLabel):
                        file = ViewerRequest(citation: citation, hostID: hostID, workspaceID: ws, hostLabel: hostLabel)
                    case .ambiguous(let cited, let candidates):
                        ambiguousFile = AmbiguousFileChoice(citation: cited, candidates: candidates)
                    }
                }
                return .handled
            }
            return safeLinkUrl(url.absoluteString) != nil ? .systemAction : .discarded
        })
        .confirmationDialog(
            "Choose device for \(ambiguousFile.map { ($0.citation.path as NSString).lastPathComponent } ?? "file")",
            isPresented: Binding(get: { ambiguousFile != nil }, set: { if !$0 { ambiguousFile = nil } }),
            titleVisibility: .visible
        ) {
            if let choice = ambiguousFile {
                ForEach(choice.candidates) { target in
                    let detail = [target.workspaceLabel, target.offline ? "Offline" : nil].compactMap { $0 }.joined(separator: " · ")
                    let label = detail.isEmpty ? target.hostLabel : "\(target.hostLabel) · \(detail)"
                    Button(label) {
                        ambiguousFile = nil
                        file = ViewerRequest(
                            citation: choice.citation,
                            hostID: target.hostID,
                            workspaceID: target.workspaceID,
                            hostLabel: target.hostID != browse.hostID ? target.hostLabel : nil
                        )
                    }
                }
                Button("Cancel", role: .cancel) { ambiguousFile = nil }
            }
        }
        .accessibleSheet(item: $file) { request in
            let targetBrowse = request.hostID.map { browse.pinned($0) } ?? browse
            FileViewer(browse: targetBrowse, workspaceID: request.workspaceID ?? model.workspaceID, citation: request.citation, hostLabel: request.hostLabel, autoplay: request.play, skill: request.skill)
        }
    }
}

/// The banner reads the composer's error and notice, which change with drafts; on its own it can do
/// that without the transcript and composer beside it being drawn again.
private struct TranscriptBannerSlot: View {
    let model: TranscriptModel
    let date: Date
    /// The quiet reconnect capsule floating over the transcript, or the card above it.
    let slim: Bool
    let retry: () -> Void
    let hosts: () -> Void

    var body: some View {
        if let banner = transcriptBanner(model.state, nowMs(date), sendError: model.input.view?.error, sendNotice: model.input.notice),
           banner.slim == slim {
            if slim { SlimBanner(text: banner.text).padding(.top, 8) } else { BannerCard(banner: banner, retry: retry, hosts: hosts) }
        }
    }
}

private struct BannerCard: View {
    let banner: Banner
    let retry: () -> Void
    let hosts: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(banner.text) .font(VerdeTheme.ui(14)).accessibilityIdentifier("transcriptBanner")
            if banner.busy { ProgressView().progressViewStyle(.linear) }
            switch banner.action {
            case .some(.retry): Button(action: retry) { Text("Retry").font(VerdeTheme.ui(14, bold: true)).minTarget() }
            case .some(.hosts): Button(action: hosts) { Text("Open hosts").font(VerdeTheme.ui(14, bold: true)).minTarget() }
            case nil: EmptyView()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(banner.error ? Color.red.opacity(0.12) : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12).padding(.vertical, 4)
    }
}

/// The owning device is offline: one quiet line over the cached transcript, with Retry. The
/// composer below keeps the draft; Send stays disabled until the core reconnects.
private struct OfflineStrip: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "wifi.slash").font(.caption).accessibilityHidden(true)
            Text(text).font(.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(action: retry) { Text("Retry").font(VerdeTheme.ui(12, bold: true)).frame(minHeight: 32) }
                .buttonStyle(.plain).foregroundStyle(VerdeTheme.accent).hoverEffect()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("offlineStrip")
    }
}

private struct PlaceholderView: View {
    let kind: TranscriptPlaceholder
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            switch kind {
            case .loading:
                ProgressView()
                Text("Loading conversation…")
            case .missing: Text("This chat is no longer on the host.")
            case .offline:
                Text("This conversation will load when its device is reachable.")
                Button("Retry", action: retry).buttonStyle(PrimaryButtonStyle(fullWidth: false))
            case .empty: Text("No messages yet.")
            case .error:
                Text("Couldn't load this conversation.")
                Button("Retry loading", action: retry).buttonStyle(PrimaryButtonStyle(fullWidth: false))
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.secondary)
        .padding(32)
        .accessibilityIdentifier("transcript-placeholder")
    }
}

/// Reading the newest output, with hysteresis: it starts within `bottomSlack` of the end and only
/// stops past `bottomRelease`, so a bar appearing or a row re-measuring can't flip it each pass.
func transcriptAtBottom(_ current: Bool, gap: CGFloat) -> Bool {
    if gap <= bottomSlack { return true }
    if gap > bottomRelease { return false }
    return current
}

/// Past this distance from the end the reader has left the newest output.
let bottomRelease: CGFloat = 120

/// The newest rows include your own message that is still on its way (just sent).
func ownSendAtTail(_ items: [TranscriptItem]) -> Bool {
    items.suffix(3).contains { item in
        if case .message(let row) = item { return row.role == "user" && (row.delivery == "optimistic" || row.delivery == "failed") }
        return false
    }
}

private struct BottomOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

/// Softens both cropped scroll edges without changing the Companion's viewport or tail spacing.
private struct CompanionTranscriptFade: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 18)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 18)
                }
            }
        } else { content }
    }
}

/// Starts at the newest row; older pages prepend above without moving the reading position,
/// and new output is followed only while the reader is at the bottom.
private struct TranscriptList: View {
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    let model: TranscriptModel
    let page: ChatPage?
    let approval: ChatApproval?
    let turn: ChatTurn?
    /// Running background tasks, pinned above the composer (U1).
    var background: [ChatBackgroundTask] = []
    var find: ChatFind? = nil
    private var detached: Bool { page?.detached_from_tail == true }
    private var findItem: String? { chatFindItemID(find?.active_message_id, in: model.items) }
    private var findScrollKey: String? {
        guard let item = findItem else { return nil }
        return "\(item)#\(find?.active_occurrence_index ?? 0)#\(find?.query ?? "")"
    }

    @State private var position: String?
    @State private var initialScrollComplete = false
    @State private var atBottom = true
    /// The reader wants the newest output. iOS 18 tracks it from scroll phases so late row
    /// measurements can be followed; iOS 17 mirrors `atBottom`.
    @State private var follow = true
    @State private var viewport: CGFloat = 0
    @State private var cardVisible = false
    /// "Latest" is shown; follows `wantsLatest` after a short settle so a resize can't flip it
    /// back and forth within one layout pass.
    @State private var showLatest = false
    @Environment(\.compactChat) private var compact
    @Environment(\.adaptive) private var adaptive
    /// R2: crew pills, approval cards and Remembered chips between a companion's messages.
    @Environment(\.companionTranscriptExtras) private var extras
    /// R8: in a companion's chat, the running turn shows as one compact status row.
    @Environment(\.companionLiveStatus) private var liveStatus
    /// The companion keeps the reading position across its sheet and pane (nil elsewhere).
    @Environment(\.transcriptScrollMemory) private var scrollMemory

    /// Changes whenever the bottom of the transcript grows (new row, streaming delta, turn state).
    private func tailKey(_ items: [TranscriptItem]) -> String {
        transcriptTailKey(items) + model.questions.cards.filter(\.open).map { "|" + $0.id + $0.status }.joined()
    }

    private var wantsLatest: Bool { !atBottom && !follow && !model.items.isEmpty }

    var body: some View {
        ScrollViewReader { proxy in
            GeometryReader { outer in list(proxy: proxy, outer: outer) }
                .onChange(of: model.browse.session?.questionContext, initial: true) { _, _ in revealQuestionContext() }
                .onChange(of: findScrollKey) { _, _ in
                    guard let item = findItem else { return }
                    follow = false
                    proxy.scrollTo(item, anchor: .center)
                }
                .onChange(of: detached) { old, current in
                    if old && !current && follow { proxy.scrollTo(bottomID, anchor: .bottom) }
                }
                .onChange(of: model.items.count) { _, _ in revealQuestionContext() }
                // Reply: a quote's source message, scrolled into the middle.
                .onChange(of: model.revealRequest) { _, request in
                    guard let request else { return }
                    follow = false
                    withAnimation(reducedMotion || AppearanceSettings.shared.reducedMotion ? nil : .default) {
                        proxy.scrollTo(request.itemID, anchor: .center)
                    }
                    model.revealHandled()
                }
        }
        .environment(\.transcriptFind, find)
        .onChange(of: position) { _, value in
            scrollMemory?.position = value
            if detached, let value, model.items.suffix(2).contains(where: { $0.id == value }) { model.loadNewer() }
        }
        .onChange(of: atBottom) { _, nearBottom in
            if detached && nearBottom { model.loadNewer() }
        }
        .onChange(of: follow) { _, value in scrollMemory?.follow = value }
        // Ordinary chats pin the timer above the composer. Companion chats
        // have their own expandable status row in the transcript.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if liveStatus == nil, let item = model.items.last, case .working = item {
                TranscriptRow(item: item, model: model, turnStartedAt: turn?.started_at_ms)
                    .frame(maxWidth: transcriptTextWidth, alignment: .leading)
                    .padding(.horizontal, 12)
            }
        }
        .task(id: wantsLatest) {
            guard wantsLatest else { showLatest = false; return }
            try? await Task.sleep(for: .milliseconds(250))
            if !Task.isCancelled && wantsLatest { showLatest = true }
        }
    }

    private func revealQuestionContext() {
        guard initialScrollComplete, let session = model.browse.session, let context = session.questionContext,
              model.threadID == context.thread, model.workspaceID == context.workspace,
              !model.items.isEmpty else { return }
        session.questionContext = nil
        _ = model.reveal(messageID: context.message)
    }

    /// The background bar's measured height: the room kept under the last row so the bar, which
    /// overlays the list's bottom edge, never covers a row (I14-1). Only the content's padding
    /// depends on it, never the bar itself, so it can't feed back into its own layout.
    @State private var backgroundBarHeight: CGFloat = 52

    /// I14-2: scrolls the task's row into view and flashes it.
    private func showBackground(_ task: ChatBackgroundTask, _ proxy: ScrollViewProxy) {
        let id = "b:" + task.row_id
        let items = model.items
        let nearEnd = (items.lastIndex { $0.id == id }).map { $0 >= items.count - 3 } ?? false
        withAnimation(reducedMotion || AppearanceSettings.shared.reducedMotion ? nil : .default) {
            // P14-2: a task at the end is shown by going to the bottom, where the bar's room keeps it
            // clear and no "Latest" strip appears over it; an older one is centred.
            if nearEnd { follow = true; proxy.scrollTo(bottomID, anchor: .bottom) }
            else { follow = false; proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.4)) }
        }
        let key = backgroundHighlightKey(task.row_id)
        model.disclosure.setFlag(key, true)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2500))
            model.disclosure.setFlag(key, false)
        }
    }

    private func jumpToLatest(_ proxy: ScrollViewProxy) {
        follow = true
        showLatest = false
        if detached { model.jumpToLatest(); return }
        withAnimation(reducedMotion || AppearanceSettings.shared.reducedMotion ? nil : .default) { proxy.scrollTo(bottomID, anchor: .bottom) }
    }

    @ViewBuilder private func rows(_ items: [TranscriptItem], lazy: Bool, proxy: ScrollViewProxy? = nil) -> some View {
        PageHeader(page: page, loadOlder: { model.loadOlder(force: true) }).id(headerID)
        let windows: [(from: Int64?, until: Int64?)?] = extras == nil ? [] : transcriptInsertWindows(items.map(transcriptItemTime))
        // R8: the running turn's tool rows fold into the live status row (finished turns keep their group).
        let live: Set<String> = liveStatus == nil || find?.active == true ? [] : liveToolItemIDs(items, turnActive: turn.map { activeTurn($0.status) } ?? false)
        let answers = resolvedQuestionsByItem(model.questions.cards, items: items, hidden: live)
        let settled = hiddenDelegations(items, answers: answers)
        let today = Calendar.current.startOfDay(for: Date())
        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            if case .working(let running, let waiting) = item, let liveStatus {
                let question = model.questions.cards.first { $0.open && $0.turn_id == running.turn_id }
                CompanionLiveStatusRow(status: liveStatus, turn: running, waiting: waiting || question != nil,
                                       details: items.filter { live.contains($0.id) }, folded: items.filter { $0.kindName == "CrewExchange" }, model: model) {
                    let approval = items.first(where: { if case .approval = $0 { return true }; return false })
                    guard let proxy, let id = approval?.id ?? question.map({ "question:" + $0.id }) else { return }
                    withAnimation(reducedMotion || AppearanceSettings.shared.reducedMotion ? nil : .default) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
                .id(item.id)
            } else if !live.contains(item.id) && item.id != "working" && !settled.contains(item.id) {
                TranscriptRow(item: item, model: model, turnStartedAt: turn?.started_at_ms, day: today)
                    // A streaming reply re-publishes every row many times a second; only changed ones draw.
                    .equatable()
                    .frame(maxWidth: (compact ? nil : transcriptRowCap(item, tier: adaptive.tier)) ?? .infinity, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .id(item.id)
                    .onAppear {
                        // Only auto-prefetch older pages once the reader has scrolled up away from the live tail,
                        // so opening a thread with collapsed tool calls never triggers an unsolicited history fetch.
                        if lazy && !follow && index < prefetchItems { model.loadOlder() }
                        if case .approval = item { cardVisible = true }
                    }
                    .onDisappear { if case .approval = item { cardVisible = false } }
            }
            if let cards = answers[item.id], let session = model.browse.session {
                ForEach(cards) { card in
                    QuestionCardView(card: card, session: session, feed: model.questions)
                        .frame(maxWidth: transcriptTextWidth).frame(maxWidth: .infinity)
                        .id("question:" + card.id)
                }
            }
            // The skills its tool calls opened, also while the row is folded into the live status or a group.
            let skills = skillUseChips(item, workspaceID: model.workspaceID, threadID: model.threadID)
            if !skills.isEmpty {
                SkillUseChips(chips: skills)
                    .frame(maxWidth: (compact ? nil : transcriptRowCap(item, tier: adaptive.tier)) ?? .infinity, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .id("skills:" + item.id)
            }
            // Chips stay where their tool call happened, even when its row is folded into the live status.
            if let extras {
                let window = index < windows.count ? windows[index] : nil
                if let extra = extras.after(item, window?.from, window?.until, window != nil) {
                    extra.frame(maxWidth: .infinity, alignment: .leading).id("x:" + item.id)
                }
            }
        }
        if let session = model.browse.session {
            ForEach(model.questions.cards.filter(\.open)) { card in
                QuestionCardView(card: card, session: session, feed: model.questions) {
                    if let message = card.contextMessage, model.reveal(messageID: message) { return }
                    if let row = items.last(where: { if case .message = $0 { return true }; return false }) {
                        follow = false
                        proxy?.scrollTo(row.id, anchor: .center)
                    }
                }
                .frame(maxWidth: transcriptTextWidth).frame(maxWidth: .infinity)
                .id("question:" + card.id)
            }
        }
        // The background bar's room sits above the bottom marker, so "scroll to the bottom" leaves
        // the last row clear of the bar (I14-1).
        if !background.isEmpty { Color.clear.frame(height: backgroundBarHeight + 8).accessibilityHidden(true) }
        Color.clear.frame(height: 1).id(bottomID)
            .onAppear { if detached { model.loadNewer() } }
            .background(GeometryReader { g in
                Color.clear.preference(key: BottomOffsetKey.self, value: g.frame(in: .named("transcript")).maxY)
            })
    }

    private func list(proxy: ScrollViewProxy, outer: GeometryProxy) -> some View {
                // Observe rows inside the deferred content instead of capturing
                // a snapshot that can stay on the optimistic Sending row.
                RenderProbe.hit("TranscriptList")
                let items = model.items
                return ZStack(alignment: .top) {
                    ScrollView {
                        // I6-1: a lazy stack re-estimates rows it hasn't measured whenever content
                        // above the viewport changes height (a tool group collapsing, the composer
                        // resizing) and could loop for minutes placing them. Ordinary chats are laid
                        // out eagerly, so every height is known; only very long ones stay lazy.
                        if items.count <= eagerTranscriptLimit {
                            VStack(alignment: .leading, spacing: compact ? 4 : 8) { rows(items, lazy: false, proxy: proxy) }
                                .scrollTargetLayout()
                                .padding(.horizontal, compact ? 10 : 12).padding(.vertical, compact ? 6 : 8)
                        } else {
                            LazyVStack(alignment: .leading, spacing: compact ? 4 : 8) { rows(items, lazy: true, proxy: proxy) }
                                .scrollTargetLayout()
                                .padding(.horizontal, compact ? 10 : 12).padding(.vertical, compact ? 6 : 8)
                        }
                    }
                    // On the list alone, so the bars over it keep their own identifiers.
                    .accessibilityIdentifier("transcript-list")
                    .coordinateSpace(name: "transcript")
                    .modifier(CompanionTranscriptFade(enabled: compact))
                    // A bar over the bottom edge (I2-1), drawn as an overlay so it never changes the
                    // scroll view's size or insets: resizing the lazy transcript while scrolled up
                    // made its layout loop (I3-1). It only shows away from the newest output.
                    .overlay(alignment: .bottom) {
                        VStack(spacing: 0) {
                            if detached || showLatest { LatestStrip(detached: detached) { jumpToLatest(proxy) } }
                            // U1: running tasks above the composer; a tap shows the task's row.
                            BackgroundTasksBar(tasks: background) { task in showBackground(task, proxy) }
                                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                                    guard height > 0 && abs(height - backgroundBarHeight) > 1 else { return }
                                    backgroundBarHeight = height
                                    if follow && !detached { proxy.scrollTo(bottomID, anchor: .bottom) }
                                }
                        }
                    }
                    // Scrolling or tapping the transcript puts the keyboard away (I-KB); the tap is
                    // simultaneous, so rows, links and buttons still get it.
                    .scrollDismissesKeyboard(.interactively)
                    .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() }, including: model.questions.cards.contains(where: \.open) ? .subviews : .all)
                    .scrollPosition(id: $position)
                    .modifier(BottomAnchor())
                    // Lazy rows start at estimated heights, so the initial bottom offset can land
                    // past the measured content. Re-anchor after measurement without hiding the
                    // scroll view: opacity zero can leave UIKit-backed rows unpainted even after
                    // their accessibility/layout tree has appeared.
                    .task {
                        // A remembered reading position (the companion moving between sheet and
                        // pane) is restored instead of jumping to the newest output.
                        let saved: String? = scrollMemory?.follow == false ? scrollMemory?.position : nil
                        if let saved {
                            follow = false
                            atBottom = false
                            position = saved
                        }
                        for _ in 0..<3 {
                            try? await Task.sleep(for: .milliseconds(30))
                            if let saved { proxy.scrollTo(saved, anchor: .top) } else { proxy.scrollTo(bottomID, anchor: .bottom) }
                        }
                        guard !Task.isCancelled else { return }
                        initialScrollComplete = true
                        revealQuestionContext()
                    }
                    // A resize reflows every row; keep the reader on the row they were reading.
                    .onChange(of: outer.size.width) {
                        // Pass 16: a reader at the end (the companion panel opening, a sidebar) stays at
                        // the end once the rows reflow, even if the reflow briefly moved the offset.
                        if !detached && (follow || atBottom) {
                            follow = true
                            proxy.scrollTo(bottomID, anchor: .bottom)
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(250))
                                if follow && !detached { proxy.scrollTo(bottomID, anchor: .bottom) }
                            }
                        } else if let position { proxy.scrollTo(position, anchor: .top) }
                    }
                    .onPreferenceChange(BottomOffsetKey.self) { maxY in
                        // iOS 18 reads the scroll geometry instead (TailFollower).
                        if #available(iOS 18.0, *) { return }
                        let bottom = transcriptAtBottom(atBottom, gap: maxY - viewport)
                        if bottom != atBottom { atBottom = bottom }
                        if bottom != follow { follow = bottom }
                    }
                    // Your own send always follows to the bottom (I8-4), now and once the new rows
                    // (or a failure) have landed.
                    .onChange(of: model.ownSends) {
                        follow = true
                        proxy.scrollTo(bottomID, anchor: .bottom)
                        Task { @MainActor in
                            for delay in [300, 900] {
                                try? await Task.sleep(for: .milliseconds(delay))
                                if follow && !detached { proxy.scrollTo(bottomID, anchor: .bottom) }
                            }
                        }
                    }
                    .onChange(of: tailKey(items)) {
                        // Your own message always brings the transcript to the new turn (I3-6).
                        if ownSendAtTail(items) && !follow { follow = true }
                        // `follow` still describes the layout before this change.
                        if follow && !detached { proxy.scrollTo(bottomID, anchor: .bottom) }
                    }
                    .modifier(TailFollower(follow: $follow, atBottom: $atBottom, output: tailKey(items),
                                           nearTop: { model.loadOlder() }) { if !detached { proxy.scrollTo(bottomID, anchor: .bottom) } })

                    ApprovalBanner(approval: approval, cardVisible: cardVisible, controller: model.approvals) {
                        guard let approval else { return }
                        follow = false
                        withAnimation(reducedMotion || AppearanceSettings.shared.reducedMotion ? nil : .default) { proxy.scrollTo("approval:\(approval.turn_id):\(approval.call_id)", anchor: .center) }
                    }

                }
            .onAppear { viewport = outer.size.height }
            .onChange(of: outer.size.height) { old, height in
                viewport = height
                // The keyboard, the composer growing or an attachment strip: a reader at the
                // newest output stays there (I6-2). A reader scrolled up keeps their offset; a
                // programmatic jump there moved the transcript and fed the layout loop.
                if follow && abs(height - old) > 1 { proxy.scrollTo(bottomID, anchor: .bottom) }
            }
    }
}

/// "Latest" under the transcript while the reader is scrolled up; a tap follows the newest output.
private struct LatestStrip: View {
    var detached = false
    let jump: () -> Void

    var body: some View {
        Button(action: jump) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold))
                Text(detached ? "Viewing earlier messages · Jump to latest" : "Latest").font(VerdeTheme.ui(13, bold: true))
            }
            .foregroundStyle(VerdeTheme.accent)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(VerdeTheme.panel)
        .overlay(alignment: .top) { Rectangle().fill(VerdeTheme.border).frame(height: 1) }
        .accessibilityLabel("Jump to latest")
        .accessibilityIdentifier("transcript-latest")
    }
}

/// Diffs and images render after a jump to the newest row, and a finished turn drops its working
/// row, so lazy rows settle to heights that differ from their estimates. That can leave the offset
/// in blank space past the content. While the reader follows the tail, re-anchor once the geometry
/// has been quiet for a moment; their own scroll stops following until they rest at the end.
///
/// A jump to the bottom realizes rows at estimated heights, so it moves the geometry again. Anchoring
/// on every change turned that into a loop that threw the transcript around (worst while the
/// composer was resized), so re-anchors wait for the geometry to settle and stay capped until output or dimensions change.
private struct TailFollower: ViewModifier {
    @Binding var follow: Bool
    @Binding var atBottom: Bool
    /// Changes with new output; restores the re-anchor allowance.
    let output: String
    /// The reader reached the oldest loaded rows (pages the eager stack).
    var nearTop: () -> Void = {}
    let anchor: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(TailFollowerGeometry(follow: $follow, atBottom: $atBottom, output: output, nearTop: nearTop, anchor: anchor))
        } else { content }
    }
}

/// Re-anchors allowed per layout before following gives up; new output or dimensions reset it.
private let tailReanchors = 3
/// Quiet time before a settled geometry is re-anchored after a viewport resize/reflow.
private let tailSettle: Duration = .milliseconds(150)
/// Bounded cadence for following streaming content growth without starving on rapid frames.
private let tailGrowthCadence: Duration = .milliseconds(32)
/// Chats up to this many rows are laid out eagerly (I6-1).
let eagerTranscriptLimit = 160

/// The scroll geometry the follower reacts to, coarse enough that sub-point re-layouts don't
/// count as changes.
struct TailGeometry: Equatable {
    var gap: CGFloat
    var content: CGFloat
    var container: CGFloat
    var width: CGFloat
    var nearTop: Bool

    init(offset: CGFloat, insetTop: CGFloat, insetBottom: CGFloat, content: CGFloat, container: CGFloat, width: CGFloat = 0) {
        let last = max(-insetTop, content + insetBottom - container)
        gap = ((last - offset) / 4).rounded() * 4
        self.content = content.rounded()
        self.container = container.rounded()
        self.width = width.rounded()
        nearTop = offset + insetTop < 400
    }
}

/// Tracks the active scheduled re-anchor token so a cancelled older sleep cannot
/// clear a newer pending anchor's state when it resumes.
struct TailPendingGate {
    private(set) var token: UInt64 = 0
    private(set) var active = false
    private(set) var isGrowth = false

    mutating func begin(contentGrew: Bool) -> UInt64 {
        token &+= 1
        active = true
        isGrowth = contentGrew
        return token
    }

    mutating func cancel() {
        token &+= 1
        active = false
        isGrowth = false
    }

    mutating func complete(_ finishedToken: UInt64, cancelled: Bool) -> Bool {
        guard !cancelled, finishedToken == token else { return false }
        active = false
        isGrowth = false
        return true
    }
}

/// Bookkeeping that must not re-render the transcript: writing it on every scroll frame (as
/// `@State`) re-evaluated the scroll view inside its own layout pass.
@available(iOS 18.0, *)
private final class TailState {
    var phase: ScrollPhase = .idle
    var geometry: TailGeometry?
    var allowance = tailReanchors
    var pending: Task<Void, Never>?
    var gate = TailPendingGate()
}

@available(iOS 18.0, *)
private struct TailFollowerGeometry: ViewModifier {
    @Binding var follow: Bool
    @Binding var atBottom: Bool
    let output: String
    let nearTop: () -> Void
    let anchor: () -> Void
    @State private var tail = TailState()

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, next in
                tail.phase = next
                // Dragging the transcript puts the keyboard away (I3-5).
                if next == .interacting { if follow { follow = false }; tail.pending?.cancel(); tail.pending = nil; tail.gate.cancel(); dismissKeyboard() }
                if next == .idle, !follow, abs(tail.geometry?.gap ?? 0) <= bottomSlack { follow = true }
            }
            .onScrollGeometryChange(for: TailGeometry.self) { g in
                TailGeometry(offset: g.contentOffset.y, insetTop: g.contentInsets.top, insetBottom: g.contentInsets.bottom,
                             content: g.contentSize.height, container: g.containerSize.height, width: g.containerSize.width)
            } action: { previous, next in
                tail.geometry = next
                // Decoded images can resize rows without new output. Each new content height,
                // like a viewport reflow, needs its own allowance; offset-only retries stay capped.
                if previous.content != next.content || previous.container != next.container || previous.width != next.width {
                    tail.allowance = tailReanchors
                }
                let contentGrew = next.content > previous.content && previous.container == next.container && previous.width == next.width
                if next.nearTop && !previous.nearTop && !follow { nearTop() }
                let bottom = transcriptAtBottom(atBottom, gap: next.gap)
                if bottom != atBottom { atBottom = bottom }
                schedule(contentGrew: contentGrew)
            }
            .onChange(of: follow) { _, following in
                if following { tail.allowance = tailReanchors } else { tail.pending?.cancel(); tail.pending = nil; tail.gate.cancel() }
            }
            .onChange(of: output) { tail.allowance = tailReanchors }
            .onDisappear { tail.pending?.cancel(); tail.pending = nil; tail.gate.cancel() }
    }

    /// Re-anchors while following the bottom. Streaming content growth runs on a bounded
    /// non-starving cadence (`tailGrowthCadence`) instead of endlessly resetting `tailSettle`,
    /// while viewport/width reflows still debounce cleanly for `tailSettle`.
    private func schedule(contentGrew: Bool = false) {
        guard follow, tail.phase == .idle, abs(tail.geometry?.gap ?? 0) > bottomSlack else {
            tail.pending?.cancel()
            tail.pending = nil
            tail.gate.cancel()
            return
        }
        if contentGrew, tail.gate.active, tail.gate.isGrowth {
            // A growth anchor is already queued; let it fire instead of starving on rapid frames.
            return
        }
        tail.pending?.cancel()
        let tail = tail
        let token = tail.gate.begin(contentGrew: contentGrew)
        let delay = contentGrew ? tailGrowthCadence : tailSettle
        tail.pending = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard tail.gate.complete(token, cancelled: Task.isCancelled) else { return }
            tail.pending = nil
            guard follow, tail.phase == .idle, abs(tail.geometry?.gap ?? 0) > bottomSlack else { return }
            if tail.allowance > 0 {
                tail.allowance -= 1
                // The panel animates its width; a corrective scroll must land immediately
                // rather than inherit that animation and trigger more reflow retries.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { anchor() }
            } else { follow = false }
        }
    }
}

/// The initial offset is the newest row. iOS 18 limits the anchor to the initial offset so it
/// never fights `scrollPosition` when content changes; iOS 17 applies it to size changes too.
private struct BottomAnchor: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.defaultScrollAnchor(.bottom, for: .initialOffset)
        } else {
            content.defaultScrollAnchor(.bottom)
        }
    }
}

private struct PageHeader: View {
    let page: ChatPage?
    let loadOlder: () -> Void

    var body: some View {
        HStack {
            Spacer()
            if let page {
                if page.loading {
                    ProgressView().controlSize(.small)
                    Text("Loading earlier messages…") .font(VerdeTheme.ui(13)).foregroundStyle(.secondary)
                } else if page.has_older {
                    Button(action: loadOlder) {
                        Text("Load earlier messages").font(VerdeTheme.ui(13, bold: true)).frame(minHeight: 44).contentShape(Rectangle())
                    }
                } else {
                    Text("Start of conversation") .font(VerdeTheme.ui(12)).foregroundStyle(.tertiary)
                }
            }
            Spacer()
        }
        .padding(8)
    }
}

private struct StopBar: View {
    let state: TranscriptState
    let stop: () -> Void

    var body: some View {
        if state.turn != nil {
            HStack {
                Text(state.stopping ? "Stopping the current turn…" : "The agent is working.") .font(VerdeTheme.ui(14))
                Spacer()
                if state.stopping {
                    Button("Stopping…") {}.buttonStyle(.bordered).disabled(true)
                } else {
                    Button("Stop", action: stop).buttonStyle(PrimaryButtonStyle(fullWidth: false)).tint(.red).disabled(!state.canStop)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.bar)
            .accessibilityIdentifier("stop-bar")
        }
    }
}

// MARK: - Rows

extension TranscriptRow: Equatable {
    /// Nothing else a row shows comes in through its parent: what it reads from `model` is observed.
    nonisolated static func == (a: TranscriptRow, b: TranscriptRow) -> Bool {
        a.model === b.model && a.turnStartedAt == b.turnStartedAt && a.day == b.day && a.item.drawsLike(b.item)
    }
}

struct TranscriptRow: View {
    let item: TranscriptItem
    let model: TranscriptModel
    let turnStartedAt: Int64?
    /// Today, for rows whose time says "3:05 PM" today and the date from tomorrow on.
    var day: Date? = nil

    @Environment(\.transcriptFind) private var find

    var body: some View {
        let _ = RenderProbe.hit("TranscriptRow")
        switch item {
        case .message(let row): MessageRow(row: row, model: model).environment(\.chatFindHighlight, find?.highlight(row.id))
        case .tool(let row): ToolCard(row: row, child: false, disclosure: model.disclosure, source: model)
        case .toolGroup(let rows, let subagent):
            ToolGroupCard(rows: rows, subagent: subagent, turnStartedAt: turnStartedAt, disclosure: model.disclosure, source: model)
        case .think(let row): ThinkCard(row: row, model: model).environment(\.chatFindHighlight, find?.highlight(row.id))
        case .diff(let row): DiffCard(id: row.id, text: row.body, source: model, disclosure: model.disclosure).environment(\.chatFindHighlight, find?.highlight(row.id))
        case .notice(let row):
            if row.author == "git" {
                GitCommitNoticeCard(bodyText: row.body)
            } else { NoticeRow(row: row, model: model).environment(\.chatFindHighlight, find?.highlight(row.id)) }
        case .usage(_, let usage): UsageCard(usage: usage)
        case .childNotification(let row, let notifications):
            // A batched delivery stacks its rows tightly in one container with thin dividers.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(notifications.enumerated()), id: \.offset) { index, notification in
                    if index > 0 { Divider().overlay(VerdeTheme.border) }
                    ChildResultRow(row: row, index: index, notification: notification, model: model)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        case .working(let turn, let waiting):
            if waiting || !model.questions.cards.contains(where: { $0.open && $0.turn_id == turn.turn_id }) {
                WorkingRow(turn: turn, waitingApproval: waiting)
            }
        case .approval(let approval): ApprovalCard(approval: approval, controller: model.approvals, disclosure: model.disclosure)
        case .background(let rows): BackgroundTaskCard(rows: rows, disclosure: model.disclosure)
        case .routine(let row): RoutineRow(row: row, model: model).environment(\.chatFindHighlight, find?.highlight(row.id))
        case .decisionResolved(_, let resolved): DecisionResolvedRow(resolved: resolved)
        case .crewExchange(let exchange, let rows): CrewExchangeRow(exchange: exchange, rows: rows, model: model, turnStartedAt: turnStartedAt)
        case .delegation(_, let event): DelegationRow(event: event, feed: model.questions)
        }
    }
}

private struct MessageRow: View {
    let row: ChatRow
    let model: TranscriptModel
    @Environment(\.compactChat) private var compact
    /// The companion's name in its own chat (the quoted author of its replies).
    @Environment(\.companionSpeaker) private var speaker
    /// R6: the roster, for a companion sender's avatar and current name.
    @Environment(\.companionLauncher) private var companionLauncher
    @State private var selecting = false

    private var attribution: RowAttribution {
        let roster = (companionLauncher?.model.companions ?? []).map { (id: $0.id, name: $0.name, thread: $0.thread_id) }
        return rowAttribution(role: row.role, body: row.body, rowID: row.id, messageID: row.message_id, senderKind: row.sender?.kind,
                              senderID: row.sender?.companion_id, senderName: row.sender?.name, companions: roster, author: row.author)
    }

    var body: some View {
        let _ = RenderProbe.hit("MessageRow")
        let who = attribution
        // Yours: the human's turns (and steers). A companion's or an agent's words sit apart from them.
        let mine = who.speaker == .you
        let plain = (who.speaker == .you && !who.steered) || who.speaker == .assistant
        if plain && isVoiceSpeaker(row.author) {
            VoiceMessageRow(row: row, mine: mine, compact: compact)
        } else if compact && plain {
            CompactMessageRow(row: row, model: model, mine: mine, shown: who.shown)
        } else {
            regular(mine: mine, who: who)
        }
    }

    @ViewBuilder private func speakerLabel(_ who: RowAttribution, mine: Bool) -> some View {
        switch who.speaker {
        case .companion(let id, let name):
            HStack(spacing: 5) {
                if let entry = companionLauncher?.model.companions.first(where: { $0.id == id }) {
                    CompanionAvatar(entry: entry, width: 16, badges: false, decorative: true).frame(width: 20, height: 20)
                }
                Text(name).font(.caption.weight(.medium)).foregroundStyle(VerdeTheme.accent)
            }
        case .agent:
            let label = row.author.hasPrefix("Agent \u{00b7} ") ? row.author : "Agent"
            Label(label, systemImage: "arrow.turn.down.right").font(.caption.weight(.medium)).foregroundStyle(VerdeTheme.accent)
        case .you, .assistant:
            Text(mine ? "You" : (row.author.isEmpty ? "Assistant" : row.author)).font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        if who.steered {
            Text("· steered").font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle)
        }
    }

    private func regular(mine: Bool, who: RowAttribution) -> some View {
        let shown = who.shown
        let agentStyled = who.speaker != .you && who.speaker != .assistant
        return HStack {

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    speakerLabel(who, mine: mine)
                    if let label = deliveryLabel(row.delivery), !(mine && row.delivery == "failed") {
                        Text(label) .font(VerdeTheme.ui(10)).foregroundStyle(row.delivery == "failed" ? VerdeTheme.danger : Color.secondary)
                    }
                }
                if let reply = row.reply_to {
                    ReplyQuoteBlock(reply: reply, device: replyDevice(reply, model: model)) { model.reveal(messageID: reply.message_id) }
                }
                if !row.attachments.isEmpty {
                    AttachmentStrip(browse: model.browse, workspaceID: model.workspaceID, threadID: model.threadID, row: row, longest: 160)
                }
                if !shown.isEmpty {
                    // Prompts and replies both go through the core's markdown AST (desktop parity).
                    MarkdownText(text: mine || agentStyled ? shown : streamTail(row), model: model, streaming: !mine && !agentStyled && row.delivery == "streaming", previews: true)
                }
                if mine && row.delivery == "failed" { FailedSendBar(row: row, model: model) }
                ReactionChips(row: row, model: model)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(mine ? VerdeTheme.user : VerdeTheme.assistant,
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if agentStyled { RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.accent.opacity(0.5)) }
            }
            .contextMenu { MessageMenu(text: shown, model: model, selecting: $selecting, row: row, replyAuthor: replyAuthor(who)) }
        }
        .accessibilityIdentifier("message-row")
        .accessibleSheet(isPresented: $selecting) {
            SelectTextSheet(text: renderedPlainText(shown, model: model), reply: replyHandler(row, text: shown, author: replyAuthor(who), model: model))
        }
    }

    /// Who a reply to this message quotes: the companion, the agent, you, or the assistant's name.
    private func replyAuthor(_ who: RowAttribution) -> String {
        switch who.speaker {
        case .companion(_, let name): return name
        case .agent: return "Agent"
        case .you: return "You"
        case .assistant: return row.author.isEmpty ? (speaker ?? "Assistant") : row.author
        }
    }
}

/// The device a quote came from, when it isn't this chat's own.
@MainActor private func replyDevice(_ reply: ChatReplyTo, model: TranscriptModel) -> String? {
    let browse = model.browse
    return replyQuoteDevice(reply.host_id, ownRuntimeID: browse.state.host?.runtime_id,
                            devices: browse.hosts.rows.map { (runtimeID: $0.view?.runtime_id, label: $0.saved.label) })
}

/// Select text's Reply: quotes the selected passage of this message (nil hides Reply).
@MainActor private func replyHandler(_ row: ChatRow, text: String, author: String, model: TranscriptModel) -> ((String) -> Void)? {
    guard replyable(row, text: text, canReply: model.input.canReply) else { return nil }
    return { quote in model.input.setReply(messageID: reactionMessageID(row), quote: quote, author: author) }
}

/// A message that didn't send (S19): why, then Retry (sends the kept draft again) and Remove.
private struct FailedSendBar: View {
    let row: ChatRow
    let model: TranscriptModel

    var body: some View {
        let reason = model.input.notice ?? model.input.view?.error?.message ?? model.thread?.error?.message
        VStack(alignment: .leading, spacing: 4) {
            Label(reason.map { "Not sent. \($0)" } ?? "Not sent.", systemImage: "exclamationmark.circle")
                .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.danger)
            HStack(spacing: 8) {
                Button("Retry") { model.input.submit() }
                    .buttonStyle(TonalButtonStyle(fullWidth: false)).disabled(!model.input.canSubmit)
                Button("Remove", role: .destructive) { model.removeFailed(row.id); model.input.discardDraft() }
                    .buttonStyle(TonalButtonStyle(destructive: true, fullWidth: false))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("failed-send")
    }
}

/// A message's rendered text: the core's markdown as plain text, else the source.
@MainActor func renderedPlainText(_ text: String, model: TranscriptModel) -> String {
    guard let blocks = model.cachedMarkdown(text)?.value else { return text }
    return markdownPlainText(blocks)
}

/// Long-press on a message: copy it, or select part of its rendered text.
private struct MessageMenu: View {
    let text: String
    let model: TranscriptModel
    @Binding var selecting: Bool
    /// R8: the message to react to (long-press picker).
    var row: ChatRow? = nil
    /// Reply: the quoted author; nil hides Reply.
    var replyAuthor: String? = nil

    var body: some View {
        if let row { ReactionMenu(row: row, model: model) }
        if let row, let replyAuthor, replyable(row, text: text, canReply: model.input.canReply) {
            // The whole message; Select text quotes part of it.
            Button {
                model.input.setReply(messageID: reactionMessageID(row), quote: renderedPlainText(text, model: model), author: replyAuthor)
            } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
        }
        Button { UIPasteboard.general.string = renderedPlainText(text, model: model) } label: { Label("Copy text", systemImage: "doc.on.doc") }
        Button { UIPasteboard.general.string = text } label: { Label("Copy as Markdown", systemImage: "chevron.left.forwardslash.chevron.right") }
        Button { selecting = true } label: { Label("Select text", systemImage: "selection.pin.in.out") }
    }
}

/// A live voice turn (consecutive lines grouped by `groupVoiceRows`): yours styled like a typed
/// message (a right-aligned bubble in the Companion sheet), the companion's as assistant text on
/// the left, each under a small mic and "<speaker> · voice".
private struct VoiceMessageRow: View {
    let row: ChatRow
    let mine: Bool
    let compact: Bool

    private var speaker: String {
        if mine { return "You" }
        let name = voiceSpeakerName(row.author)
        return name.isEmpty ? "Companion" : name
    }

    var body: some View {
        content
            .contextMenu { Button("Copy message") { UIPasteboard.general.string = row.body } }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(speaker + ", by voice: " + row.body)
            .accessibilityIdentifier("message-row")
    }

    private var label: some View {
        HStack(spacing: 4) {
            Image(systemName: "mic.fill").font(.system(size: compact ? 9 : 10)).accessibilityHidden(true)
            Text(speaker + " · voice").font(compact ? VerdeTheme.ui(11) : Font.caption.weight(.medium))
        }
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var content: some View {
        if compact && mine {
            HStack(alignment: .bottom, spacing: 0) {
                Spacer(minLength: 56)
                VStack(alignment: .trailing, spacing: 2) {
                    label
                    Text(row.body).font(VerdeTheme.ui(14)).textSelection(.enabled)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(VerdeTheme.user, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        } else if compact {
            VStack(alignment: .leading, spacing: 2) {
                label
                Text(row.body).font(VerdeTheme.ui(14)).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                label
                Text(row.body).font(VerdeTheme.ui(15)).textSelection(.enabled)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(mine ? VerdeTheme.user : VerdeTheme.assistant, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// Companion sheet: your messages as compact right-aligned bubbles, replies as left-aligned ones.
private struct CompactMessageRow: View {
    let row: ChatRow
    let model: TranscriptModel
    let mine: Bool
    let shown: String
    @Environment(\.companionSpeaker) private var speaker
    @State private var selecting = false

    /// Who a reply to this message quotes.
    private var author: String { mine ? "You" : speaker ?? (row.author.isEmpty ? "Assistant" : row.author) }

    /// "You: …" / "<speaker>: …", with the quote (when this replies to a passage) read first.
    private var spoken: String {
        let who: String = mine ? "You: " : (speaker ?? (row.author.isEmpty ? "Reply" : row.author)) + ": "
        let quote: String = row.reply_to.map { replyChipTitle($0.author) + ", " + $0.quote + ". " } ?? ""
        return who + quote + shown
    }

    @ViewBuilder private var quote: some View {
        if let reply = row.reply_to {
            ReplyQuoteBlock(reply: reply, device: replyDevice(reply, model: model)) { model.reveal(messageID: reply.message_id) }
                .frame(maxWidth: 320)
        }
    }

    private var selectSheet: SelectTextSheet {
        SelectTextSheet(text: renderedPlainText(shown, model: model), reply: replyHandler(row, text: shown, author: author, model: model))
    }

    private func showQuoted() {
        if let reply = row.reply_to { _ = model.reveal(messageID: reply.message_id) }
    }

    var body: some View {
        let delivery = deliveryLabel(row.delivery)
        HStack(alignment: .bottom, spacing: 0) {
            if mine { Spacer(minLength: 56) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
                quote
                if !row.attachments.isEmpty {
                    AttachmentStrip(browse: model.browse, workspaceID: model.workspaceID, threadID: model.threadID, row: row,
                                    longest: 120, alignment: mine ? .trailing : .leading)
                }
                if !shown.isEmpty {
                    if mine {
                        MarkdownText(text: shown, model: model, previews: true)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(VerdeTheme.user, in: RoundedRectangle(cornerRadius: 12))
                    } else {
                        // I12-4: replies sit in their own bubble, inset like yours, not on the pane's edge.
                        MarkdownText(text: streamTail(row), model: model, streaming: row.delivery == "streaming", previews: true)
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(VerdeTheme.assistant, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                if let delivery {
                    Text(delivery).font(VerdeTheme.ui(10)).foregroundStyle(row.delivery == "failed" ? Color.red : Color.secondary)
                }
                ReactionChips(row: row, model: model, alignment: mine ? .trailing : .leading)
            }
            .frame(maxWidth: mine ? nil : .infinity, alignment: mine ? .trailing : .leading)
            .contextMenu { MessageMenu(text: shown, model: model, selecting: $selecting, row: row, replyAuthor: author) }
            .accessibleSheet(isPresented: $selecting) { selectSheet }
            if !mine { Spacer(minLength: 32) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
        .accessibilityAction(named: "Show quoted message", showQuoted)
        .accessibilityIdentifier("message-row")
    }
}

private func childStatusColor(_ status: ChildStatus) -> Color {
    switch status {
    case .completed: return VerdeTheme.accent
    case .blocked, .waiting_approval, .lost, .unreachable: return VerdeTheme.warning
    case .failed, .access_revoked: return VerdeTheme.danger
    default: return VerdeTheme.muted
    }
}

/// A linked child chat's result in the parent transcript: a compact row (status dot, child title,
/// status, chevron) with a one-line summary, expanding to the full reply and an Open chat action.
/// Rows the human must act on start expanded. The envelope's turn id and footer stay hidden.
private struct ChildResultRow: View {
    @Environment(\.openRoute) private var openRoute
    @Environment(\.inCrewExchange) private var inCrewExchange
    let row: ChatRow
    /// Position within a batched delivery.
    let index: Int
    let notification: ChildNotification
    let model: TranscriptModel

    var body: some View {
        let child = model.linkedThread(notification.childID)
        let preferredTitle = notification.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (preferredTitle?.isEmpty == false && preferredTitle != notification.childID)
            ? preferredTitle!
            : childTitle(childID: notification.childID, knownTitle: child?.title)
        let hostLabel = notification.hostLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let canOpenLocal = (hostLabel?.isEmpty ?? true) || child != nil
        // Per message and child, held by the transcript model for this screen session.
        let key = "\(row.id):child:\(index)"
        let fallback = notification.status.expandedByDefault || inCrewExchange
        let expanded = model.disclosure.flag(key, fallback)
        let reply = notification.reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExpandable = !reply.isEmpty || canOpenLocal
        VStack(alignment: .leading, spacing: 6) {
            Button { model.disclosure.toggle(key, fallback) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        StatusDot(color: childStatusColor(notification.status), label: notification.status.label)
                        Text(title).font(VerdeTheme.ui(15, bold: true)).lineLimit(1).truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let hostLabel, !hostLabel.isEmpty {
                            Text(hostLabel).font(VerdeTheme.ui(11)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        }
                        Text(notification.status.label).font(VerdeTheme.ui(12))
                            .foregroundStyle(childStatusColor(notification.status)).lineLimit(1).fixedSize()
                        if hasExpandable {
                            Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                        }
                    }
                    if !expanded {
                        let summary = childReplySummary(notification.reply)
                        if !summary.isEmpty || (hostLabel?.isEmpty ?? true) {
                            Text(summary.isEmpty ? "No reply" : summary).font(VerdeTheme.ui(13))
                                .foregroundStyle(summary.isEmpty ? VerdeTheme.muted : Color.secondary)
                                .lineLimit(1).truncationMode(.tail).padding(.leading, 17)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(expanded ? "Collapse" : "Expand")
            if expanded {
                if !reply.isEmpty {
                    MarkdownText(text: reply, model: model, previews: true)
                } else if hostLabel?.isEmpty ?? true {
                    Text("No reply").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                }
                if canOpenLocal {
                    HStack {
                        Spacer()
                        Button("Open chat") {
                            openRoute(.thread(workspace: child?.workspace_id ?? model.workspaceID, thread: notification.childID))
                        }
                        .accessibilityIdentifier("child-open-chat")
                    }
                    .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.accent).buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { Button("Copy reply") { UIPasteboard.general.string = notification.reply } }
        .accessibilityIdentifier("child-notification")
    }
}

private struct StatusDot: View {
    let color: Color
    let label: String
    var body: some View { Circle().fill(color).frame(width: 9, height: 9).accessibilityLabel(label) }
}

private struct ThinkCard: View {
    let row: ChatRow
    let model: TranscriptModel
    @Environment(\.chatFindHighlight) private var findHighlight

    var body: some View {
        let key = "\(row.id):think"
        let expanded = model.disclosure.flag(key) || (findHighlight?.activeMatch ?? 0) > 0
        VStack(alignment: .leading, spacing: 4) {
            Button { model.disclosure.toggle(key) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "lightbulb").font(.system(size: 12)).accessibilityHidden(true)
                    Text(commandRunning(row) ? "Thinking…" : "Thought")
                    DisclosureChevron(expanded: expanded)
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? "Collapse" : "Expand")
            if expanded && !row.body.isEmpty {
                MarkdownText(text: streamTail(row), model: model, streaming: row.delivery == "streaming").padding(.leading, 12).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NoticeRow: View {
    let row: ChatRow
    let model: TranscriptModel
    @Environment(\.compactChat) private var compact

    var body: some View {
        if isVoiceAuthor(row.author) {
            // Live conversation markers ("🎙 Live voice · …", "→ Asked Moss: …") as one quiet line.
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "waveform").font(.system(size: 10)).foregroundStyle(VerdeTheme.subtle).accessibilityHidden(true)
                Text(row.body).font(VerdeTheme.ui(compact ? 12 : 13)).foregroundStyle(VerdeTheme.muted).lineLimit(3)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2).padding(.horizontal, compact ? 0 : 4)
            .contextMenu { Button("Copy") { UIPasteboard.general.string = row.body } }
            .accessibilityElement(children: .combine)
        } else {
            regular
        }
    }

    private var regular: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !row.author.isEmpty { Text(row.author) .font(VerdeTheme.ui(10)).foregroundStyle(.secondary) }
            MarkdownText(text: row.body, model: model)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // S32: System rows are neutral, as on Android; amber is only for what waits on you.
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A scheduled routine's run: one compact event line ("Routine · name · time") instead of the
/// prompt as your bubble. Tapping it shows the prompt (selectable, with Copy); the companion's
/// reply follows as usual. Expansion is kept per row id.
private struct RoutineRow: View {
    let row: ChatRow
    let model: TranscriptModel
    @Environment(\.chatFindHighlight) private var findHighlight
    @Environment(\.compactChat) private var compact

    var body: some View {
        let key = "\(row.id):routine"
        let expanded = model.disclosure.flag(key) || (findHighlight?.activeMatch ?? 0) > 0
        let prompt = row.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = routineLabel(row)
        VStack(alignment: .leading, spacing: 4) {
            Button { model.disclosure.toggle(key) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "alarm").font(.system(size: 12)).accessibilityHidden(true)
                    Text(label).lineLimit(1).truncationMode(.tail)
                    if !prompt.isEmpty { DisclosureChevron(expanded: expanded) }
                }
                .font(compact ? VerdeTheme.ui(12) : Font.caption.weight(.medium)).foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(prompt.isEmpty)
            .accessibilityLabel(label)
            .accessibilityHint(prompt.isEmpty ? "" : (expanded ? "Hides the routine's prompt." : "Shows the routine's prompt."))
            .accessibilityValue(prompt.isEmpty ? "" : (expanded ? "Expanded" : "Collapsed"))
            .accessibilityIdentifier("routine-row")
            if expanded && !prompt.isEmpty {
                Text(findHighlight?.apply(AttributedString(prompt)) ?? AttributedString(prompt)).font(VerdeTheme.ui(compact ? 13 : 14)).foregroundStyle(VerdeTheme.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
                    .contextMenu { Button { UIPasteboard.general.string = prompt } label: { Label("Copy", systemImage: "doc.on.doc") } }
                    .accessibilityIdentifier("routine-prompt")
            }
        }
        .padding(.horizontal, compact ? 0 : 4).padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UsageCard: View {
    let usage: ChatUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(usage.provider.prefix(1).uppercased() + usage.provider.dropFirst()) usage").font(.subheadline.weight(.semibold))
            ForEach(Array(usage.limits.enumerated()), id: \.offset) { _, limit in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(limit.label) .font(VerdeTheme.ui(13))
                        Spacer()
                        Text("\(limit.percent_left)% left") .font(VerdeTheme.ui(13))
                    }
                    ProgressView(value: Double(min(limit.percent_left, 100)), total: 100)
                        .accessibilityLabel("\(limit.label) \(limit.percent_left)% left")
                    if !limit.reset.isEmpty { Text(limit.reset) .font(VerdeTheme.ui(10)).foregroundStyle(.secondary) }
                }
            }
            ForEach(Array((usage.stats + usage.recent).enumerated()), id: \.offset) { _, stat in
                HStack {
                    Text(stat.label) .font(VerdeTheme.ui(13))
                    Spacer()
                    Text(stat.value) .font(VerdeTheme.ui(13))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.assistant, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct WorkingRow: View {
    let turn: ChatTurn
    let waitingApproval: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 8) {
                StatusPip(active: !waitingApproval, attention: waitingApproval)
                // S13: waiting on you is amber (dot and text); working is the accent.
                Text(workingLabel(turn, waitingApproval: waitingApproval,
                                  elapsed: turn.started_at_ms.map { elapsedLabel($0, nowMs(context.date)) }))
                    .font(.caption.weight(.medium)).foregroundStyle(waitingApproval ? VerdeTheme.warning : VerdeTheme.accent)
            }
            .padding(.horizontal, 4).padding(.vertical, 4)
        }
        .accessibilityIdentifier("working-row")
    }
}

/// R8: the running companion turn as one compact row: the companion's animated avatar and "Working…",
/// "Thinking…" or "Needs you" (which scrolls to the approval), with the turn's tool calls behind
/// "Details".
private struct CompanionLiveStatusRow: View {
    let status: CompanionLiveStatus
    let turn: ChatTurn
    let waiting: Bool
    /// The running turn's tool items, folded in here while it runs.
    let details: [TranscriptItem]
    /// Crew exchanges: a tool running in one counts as working, though its row stays in the fold.
    var folded: [TranscriptItem] = []
    let model: TranscriptModel
    let showApproval: () -> Void
    @State private var expanded = false

    var body: some View {
        let live = companionLiveLabel(waiting: waiting, toolRunning: transcriptToolRunning(details + folded))
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                CompanionAvatar(appearance: status.appearance, state: live.state, width: 22, badges: false, decorative: true)
                    .frame(width: 28, height: 28)
                if waiting {
                    Button(action: showApproval) {
                        Text(live.label).font(VerdeTheme.ui(13, bold: true)).foregroundStyle(VerdeTheme.warning)
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(status.name) needs you")
                    .accessibilityHint("Shows the request.")
                } else {
                    Text(live.label).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.accent)
                        .accessibilityLabel("\(status.name) is \(live.label.lowercased().replacingOccurrences(of: "…", with: ""))")
                }
                Spacer(minLength: 4)
                if !details.isEmpty {
                    Button { expanded.toggle() } label: {
                        HStack(spacing: 3) {
                            Text(expanded ? "Hide details" : "Details").font(VerdeTheme.ui(12))
                            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(VerdeTheme.subtle)
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "Hide tool details" : "Show tool details")
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                }
            }
            if expanded {
                ForEach(details) { item in
                    TranscriptRow(item: item, model: model, turnStartedAt: turn.started_at_ms)
                }
            }
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-live-status")
    }
}
