import SwiftUI
import UIKit

/*
 * Everything that waits for the user on every paired host, in one place: the inbox, the button
 * that leads to it from anywhere, and the cue for a new question. The counting itself is pure
 * (NeedsYou.swift). Opening the inbox answers nothing. Nothing here is logged.
 */

// MARK: - Inputs

/// What each paired host reports now; `only` limits it to one saved host. A host this phone has no
/// access to any more is left out, with everything it had. Pass `signIn` only for global human
/// Needs-you surfaces so companion-only panels never see browser sign-ins.
@MainActor
func needsYouHosts(_ browse: BrowseModel, only: String? = nil, signIn: SignInModel? = nil,
                   nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> [NeedsYouHost] {
    let wanted = only ?? browse.pinnedHost
    return browse.hosts.rows.compactMap { row -> NeedsYouHost? in
        guard wanted == nil || wanted == row.saved.id, !isCompanionHostRevoked(row.view),
              let session = browse.hosts.session(row.saved.id) else { return nil }
        let state = browse.pinned(row.saved.id).state
        let status = deviceStatus(state)
        guard status != .unpaired else { return nil }

        // Its capabilities are only known once it answers; until then nothing is called old.
        let structured = session.supportsQuestions || session.questions.loaded || row.view?.phase != "ready"
        let reach: NeedsYouReach
        switch status {
        case .offline, .needsAttention: reach = .offline
        default:
            if structured { reach = session.questionsReady && !session.questions.stale ? .live : .stale }
            else { reach = status == .online ? .live : .stale }
        }

        let companions = decodeCompanionView(session.store.snapshots["companion"])
        let panel = decodeCompanionPanel(session, "companion_needs_you", CompanionNeedsYouView.self)
        let rows = companions?.list.companions ?? []
        let crew = decodeCompanionPanel(session, "companion_crew_index", CompanionCrewIndexView.self)?.crew ?? []
        let owned = Set(rows.map(\.thread_id) + crew.filter { $0.host == nil }.map(\.thread_id)).subtracting([""])
        let labels = Dictionary((state.workspaces?.items ?? []).map { ($0.workspace_id, $0.label) }, uniquingKeysWith: { a, _ in a })
        func chats(_ kind: AttentionKind) -> [NeedsYouApproval] {
            (state.attention?.needs ?? []).filter { $0.kind == kind && !$0.via_agent }.map { need in
                NeedsYouApproval(workspaceID: need.workspace_id, threadID: need.thread_id,
                                 title: need.title.isEmpty ? "Untitled chat" : need.title,
                                 workspaceLabel: need.workspace_id == companionsWorkspaceID ? "" : labels[need.workspace_id] ?? "",
                                 owned: need.workspace_id == companionsWorkspaceID || owned.contains(need.thread_id))
            }
        }
        var signIns: [NeedsYouSignIn] = []
        if reach != .offline,
           let view = signIn?.view(row.saved.id), view.available, view.state == "ready" {
            let busy = Set(view.busy_ids)
            let computer = view.host.isEmpty ? row.saved.label : view.host
            signIns = view.requests.compactMap { req -> NeedsYouSignIn? in
                guard req.expires_at_ms > nowMs, !busy.contains(req.request_id) else { return nil }
                return NeedsYouSignIn(requestID: req.request_id, browser: req.browser, computer: computer, expiresAtMs: req.expires_at_ms)
            }
        }
        return NeedsYouHost(
            id: row.saved.id,
            label: row.saved.label,
            runtimeID: canonicalHostID(browse, row.saved.id),
            reach: reach,
            structured: structured,
            questions: session.questions.cards,
            questionsLoaded: session.questions.loaded,
            cards: panel?.cards ?? [],
            // A list read for one companion leaves the others out.
            cardsLoaded: companions?.supported == false || (panel?.loaded == true && (panel?.companion_id ?? "").isEmpty),
            approvals: chats(.needs_approval),
            waiting: structured ? [] : chats(.blocked).filter { !$0.owned },
            signIns: signIns,
            reported: rows.reduce(0) { $0 + $1.reportedNeeds }
        )
    }
}

extension CompanionModel {
    /// Reads what every companion on this host waits for. Always the whole list: the core keeps one,
    /// and one read for a single companion would hide the others' from the count.
    static func triggerNeedsRefresh(_ session: PairingModel) {
        guard let host = session.host, session.row?.phase == "ready", session.row?.auth_state == "paired",
              decodeCompanionView(session.store.snapshots["companion"])?.supported != false,
              decodeCompanionPanel(session, "companion_needs_you", CompanionNeedsYouView.self)?.loading != true else { return }
        let intentID = UUID().uuidString
        Task {
            try? await host.send(.companion_needs_you_refresh(EventCompanionNeedsYouRefresh(now_ms: 0, wall_time_ms: 0, intent_id: intentID)))
        }
    }
}

/// Keeps every ready host's cards current while the app is in front. The core re-reads them when
/// companions change; the slow repeat only covers a missed change.
struct NeedsYouRefresher: View {
    static let interval: Duration = .seconds(60)
    let hosts: HostsModel

    private var key: String {
        guard hosts.isForeground else { return "" }
        return hosts.rows.filter { $0.view?.phase == "ready" && $0.view?.auth_state == "paired" }
            .map { $0.saved.id + ":" + ($0.view?.instance_id ?? "") }.joined(separator: ",")
    }

    var body: some View {
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            .task(id: key) {
                guard !key.isEmpty else { return }
                while !Task.isCancelled {
                    needsYouRefresh(hosts, questions: false)
                    do { try await Task.sleep(for: Self.interval) } catch { return }
                }
            }
    }
}

/// `questions`: also re-read the question lists, which otherwise poll by themselves.
@MainActor
func needsYouRefresh(_ hosts: HostsModel, questions: Bool = true, signIn: SignInModel? = nil) {
    for row in hosts.rows {
        guard let session = hosts.session(row.saved.id), !isCompanionHostRevoked(row.view) else { continue }
        if questions { session.questionRevision += 1 }
        CompanionModel.triggerNeedsRefresh(session)
        if signIn?.view(row.saved.id)?.available == true { signIn?.refresh(row.saved.id) }
    }
}

// MARK: - The way in

struct NeedsYouLauncher {
    let browse: BrowseModel
    var signIn: SignInModel? = nil
    /// The inbox is on screen.
    var isOpen = false
    let open: () -> Void
}

private struct NeedsYouLauncherKey: EnvironmentKey { static let defaultValue: NeedsYouLauncher? = nil }
private struct NeedsYouDestinationKey: EnvironmentKey { static let defaultValue: (@MainActor () -> AnyView)? = nil }

extension EnvironmentValues {
    var needsYouLauncher: NeedsYouLauncher? {
        get { self[NeedsYouLauncherKey.self] }
        set { self[NeedsYouLauncherKey.self] = newValue }
    }
    /// The inbox screen for `.needsYou`, built by the root view.
    var needsYouDestination: (@MainActor () -> AnyView)? {
        get { self[NeedsYouDestinationKey.self] }
        set { self[NeedsYouDestinationKey.self] = newValue }
    }
}

/// The way to the inbox from every screen. It never disappears: at zero only the badge goes.
struct NeedsYouButton: View {
    @Environment(\.needsYouLauncher) private var launcher

    var body: some View {
        if let launcher {
            let count = needsYouCount(needsYouHosts(launcher.browse, signIn: launcher.signIn))
            Button(action: launcher.open) {
                Image(systemName: count > 0 ? "tray.full" : "tray")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(launcher.isOpen ? VerdeTheme.accent : count > 0 ? VerdeTheme.warning : VerdeTheme.text)
                    .frame(width: 44, height: 44)
                    .overlay(alignment: .topTrailing) { badge(count) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel("Needs you")
            .accessibilityValue(needsYouButtonValue(count))
            .accessibilityHint("Shows the questions and approvals waiting for you.")
            .accessibilityAddTraits(launcher.isOpen ? .isSelected : [])
            .accessibilityIdentifier("needs-you-button")
        }
    }

    @ViewBuilder private func badge(_ count: Int) -> some View {
        if let text = needsYouBadgeText(count) {
            Text(text).font(VerdeTheme.ui(10, bold: true)).foregroundStyle(Color.white)
                .padding(.horizontal, 4).frame(minWidth: 17, minHeight: 17)
                .background(VerdeTheme.danger, in: Capsule())
                .overlay(Capsule().stroke(VerdeTheme.panel, lineWidth: 1.5))
                .offset(x: -1, y: 3)
                .accessibilityHidden(true)
        }
    }
}

/// The button in a pushed screen's bar. Beside the chat list, the list's own header has it.
struct NeedsYouToolbar: ToolbarContent {
    let shown: Bool
    var body: some ToolbarContent {
        if shown { ToolbarItem(placement: .topBarTrailing) { NeedsYouButton() } }
    }
}

struct NeedsYouToolbarModifier: ViewModifier {
    var enabled = true
    @Environment(\.needsYouLauncher) private var launcher
    @Environment(\.adaptive) private var adaptive
    func body(content: Content) -> some View {
        content.toolbar { NeedsYouToolbar(shown: enabled && launcher != nil && !adaptive.slotVisible) }
    }
}

// MARK: - The inbox

struct NeedsYouScreen: View {
    let browse: BrowseModel
    let navigation: AppNavigation
    var signIn: SignInModel? = nil
    let open: (HostRoute) -> Void
    @AccessibilityFocusState private var focused: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                NeedsYouList(browse: browse, signIn: signIn, open: open, focused: $focused)
                    .padding(.horizontal, 12).padding(.vertical, 12)
                    .frame(maxWidth: transcriptTextWidth)
                    .frame(maxWidth: .infinity)
            }
            .refreshable { needsYouRefresh(browse.hosts, signIn: signIn) }
            // "Answer" on the cue leads to its card.
            .task(id: navigation.needsYouTarget) {
                guard let target = navigation.needsYouTarget else { return }
                await Task.yield()
                proxy.scrollTo(target, anchor: .top)
                focused = target
                navigation.needsYouTarget = nil
            }
        }
        .background(VerdeTheme.background)
        .navigationTitle("Needs you")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("needs-you-inbox")
        // Sign-ins keep themselves current. Asking again hides their rows until the computer answers,
        // so only a pull does that.
        .onAppear { needsYouRefresh(browse.hosts) }
        .onDisappear { for row in browse.hosts.rows { browse.hosts.session(row.saved.id)?.questions.clearNotice() } }
    }
}

/// The rows, shared by the inbox and the companion's "needs you" panel. A plain stack, so a
/// half-typed answer survives scrolling.
struct NeedsYouList: View {
    /// A card acts on its own host, whichever host the app has selected.
    private final class CardModels {
        private var models: [String: CompanionModel] = [:]
        @MainActor func model(_ browse: BrowseModel, host: String) -> CompanionModel {
            if let model = models[host] { return model }
            let model = CompanionModel(browse: browse.pinned(host))
            models[host] = model
            return model
        }
    }

    let browse: BrowseModel
    var signIn: SignInModel? = nil
    let open: (HostRoute) -> Void
    var focused: AccessibilityFocusState<String?>.Binding? = nil
    @State private var models = CardModels()
    /// What went wrong with a card's last action, by row.
    @State private var errors: [String: String] = [:]
    @Environment(\.openQuestionDetails) private var openQuestionDetails
    @Environment(\.openLinkedChat) private var openLinkedChat

    var body: some View {
        let hosts = needsYouHosts(browse, signIn: signIn)
        let inbox = needsYouInbox(hosts)
        let several = distinctNeedsYouHosts(hosts).count > 1
        VStack(alignment: .leading, spacing: 12) {
            ForEach(browse.hosts.rows.filter { browse.pinnedHost == nil || browse.pinnedHost == $0.saved.id }, id: \.saved.id) { row in
                if let feed = browse.hosts.session(row.saved.id)?.questions, let notice = feed.notice {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(notice).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("OK") { feed.clearNotice() }.buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityElement(children: .contain)
                }
            }
            if inbox.signIns.isEmpty && inbox.approvals.isEmpty && inbox.questions.isEmpty && inbox.onHost.isEmpty {
                Text(emptyText(hosts, total: inbox.total)).font(VerdeTheme.ui(15)).foregroundStyle(VerdeTheme.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, minHeight: 88)
                    .accessibilityIdentifier("needs-you-empty")
            }
            if !inbox.signIns.isEmpty {
                SectionTitle("Browser sign-in")
                ForEach(inbox.signIns) { entry in row(entry, several: several) }
            }
            if !inbox.approvals.isEmpty {
                SectionTitle("Approvals")
                ForEach(inbox.approvals) { entry in row(entry, several: several) }
            }
            if !inbox.questions.isEmpty {
                SectionTitle("Questions")
                ForEach(inbox.questions) { entry in row(entry, several: several) }
            }
            if !inbox.onHost.isEmpty {
                SectionTitle("Answer on the device")
                ForEach(inbox.onHost) { waiting in onHost(waiting) }
            }
            ForEach(inbox.unreachable) { host in
                Text(host.reach == .offline
                     ? "\(host.label) is offline. What it last reported is shown, and answers wait until it is back."
                     : "Updating \(host.label). You can answer once it's up to date.")
                    .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyText(_ hosts: [NeedsYouHost], total: Int) -> String {
        if total > 0 || hosts.contains(where: { $0.reach == .live && !($0.questionsLoaded || !$0.structured) }) { return "Checking…" }
        return "Nothing needs you right now."
    }

    @ViewBuilder private func row(_ entry: NeedsYouEntry, several: Bool) -> some View {
        let content = Group {
            switch entry.content {
            case .signIn(let req): signInRow(req, entry: entry, several: several)
            case .question(let card):
                if let session = browse.hosts.session(entry.host) {
                    QuestionCardView(card: card, session: session, feed: session.questions, source: several ? entry.hostLabel : nil,
                                     showsPlace: true, detailsTitle: "Open chat") { openQuestionDetails(entry.host, card) }
                }
            case .card(let card): companionCard(card, entry: entry, several: several)
            case .approval(let chat): approval(chat, entry: entry, several: several)
            }
        }
        .id(entry.id)
        if let focused { content.accessibilityFocused(focused, equals: entry.id) } else { content }
    }

    private func companionCard(_ card: CompanionNeedsYouCard, entry: NeedsYouEntry, several: Bool) -> some View {
        let rows = decodeCompanionView(browse.hosts.session(entry.host)?.store.snapshots["companion"])?.list.companions ?? []
        let name = rows.first { $0.id == card.companion_id }?.name ?? "Your companion"
        return VStack(alignment: .leading, spacing: 6) {
            TimelineView(.periodic(from: .now, by: relativeTimeRefresh)) { context in
                let age = card.created_at_ms > 0 ? agoLabel(card.created_at_ms, Int64(context.date.timeIntervalSince1970 * 1000)) : nil
                Text(rowSubtitle([name, age, several ? entry.hostLabel : nil]) ?? name)
                    .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
            }
            CompanionNeedsYouCardView(card: card, name: name, model: models.model(browse, host: entry.host), open: { route in
                if let openLinkedChat { openLinkedChat(card.host, entry.host, route) } else { open(HostRoute(host: entry.host, route: route)) }
            }, report: { errors[entry.id] = $0 })
            .disabled(entry.reach != .live)
            if let error = errors[entry.id] {
                Text(error).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.danger).textSelection(.enabled)
            }
        }
    }

    /// Pending browser sign-in: tapping opens the dedicated human-only sign-in sheet.
    private func signInRow(_ req: NeedsYouSignIn, entry: NeedsYouEntry, several: Bool) -> some View {
        let title = req.browser.isEmpty ? "Browser wants to sign in" : "\(req.browser) wants to sign in"
        let hostText = several ? (req.computer.isEmpty ? entry.hostLabel : req.computer) : nil
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(VerdeTheme.ui(14, bold: true)).textSelection(.enabled)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let nowMs = Int64(context.date.timeIntervalSince1970 * 1000)
                let left = "Expires in \(signInTimeLeft(req.expiresAtMs, nowMs))"
                Text(rowSubtitle(["Browser sign-in", left, hostText]) ?? "Browser sign-in")
                    .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
            }
            Button("Review") { signIn?.open(.request(host: entry.host, id: req.requestID)) }
                .buttonStyle(TonalButtonStyle(fullWidth: false))
                .accessibilityHint("Opens the browser sign-in approval sheet.")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.warning.opacity(0.6)))
        .accessibilityElement(children: .contain)
    }

    /// The approval's own controls are in its chat, beside what it asks to run.
    private func approval(_ chat: NeedsYouApproval, entry: NeedsYouEntry, several: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(chat.title).font(VerdeTheme.ui(14, bold: true)).textSelection(.enabled)
            Text(rowSubtitle(["Needs approval", chat.workspaceLabel, several ? entry.hostLabel : nil]) ?? "Needs approval")
                .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
            Button("Open chat") { open(HostRoute(host: entry.host, route: .thread(workspace: chat.workspaceID, thread: chat.threadID))) }
                .buttonStyle(TonalButtonStyle(fullWidth: false))
                .accessibilityHint("Approve or deny it there.")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.warning.opacity(0.6)))
        .accessibilityElement(children: .contain)
    }

    private func onHost(_ waiting: NeedsYouOnHost) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(waiting.count == 1 ? "1 waiting on \(waiting.label)" : "\(waiting.count) waiting on \(waiting.label)")
                .font(VerdeTheme.ui(14, bold: true)).textSelection(.enabled)
            Text("\(waiting.label) needs a newer Verde before you can answer from here.")
                .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
            Button("Open on \(waiting.label)") {
                let route = waiting.chat.map { BrowseRoute.thread(workspace: $0.workspaceID, thread: $0.threadID) } ?? .companion
                open(HostRoute(host: waiting.host, route: route))
            }
            .buttonStyle(TonalButtonStyle(fullWidth: false))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Cue for a new question

/// Says over the app that a question arrived, once per question. It takes no focus and stays until
/// the user acts on it; Dismiss hides only the cue. The app lock's shield covers it, and it waits
/// while that is up.
struct NeedsYouCueLayer: View {
    let browse: BrowseModel
    let covered: Bool
    /// False once the user turned notifications off for the app.
    let enabled: Bool
    let inboxOpen: Bool
    /// The chats on screen, as `host/workspace/thread`.
    let visibleThreads: [String]
    let answer: (String?) -> Void

    @State private var state = QuestionCueState()
    @State private var cue: QuestionCue?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Everything the cue depends on; anything else redraws without a new decision.
    private struct Key: Equatable {
        struct Machine: Equatable {
            let id: String
            let ready: Bool
            let open: [String]
        }
        let machines: [Machine]
        let onScreen: Set<String>
        let enabled: Bool
    }

    var body: some View {
        let hosts = needsYouHosts(browse)
        let questions = needsYouInbox(hosts).questions
        let onScreen = Set(questions.filter(isOnScreen).map(\.id))
        let key = Key(machines: distinctNeedsYouHosts(hosts).map { host in
            .init(id: host.runtimeID, ready: host.reach == .live && host.questionsLoaded, open: host.questions.filter(\.open).map(\.id))
        }, onScreen: onScreen, enabled: enabled)
        let shown = covered ? nil : cue
        ZStack(alignment: .top) {
            if let shown { banner(shown) }
        }
        .animation(reduceMotion || AppearanceSettings.shared.reducedMotion ? nil : .easeOut(duration: 0.2), value: shown)
        .onChange(of: key, initial: true) { _, _ in
            let fresh = freshQuestionCue(&state, hosts: hosts, enabled: enabled) { onScreen.contains($0.id) }
            let next = QuestionCue.merged(cue, fresh, open: enabled ? Set(questions.map(\.id)).subtracting(onScreen) : [])
            if next != cue { cue = next }
        }
        .onChange(of: shown?.text, initial: true) { _, text in
            guard let text, UIAccessibility.isVoiceOverRunning else { return }
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }

    private func isOnScreen(_ entry: NeedsYouEntry) -> Bool {
        if inboxOpen { return true }
        guard let card = entry.question else { return false }
        // The chat can be open through another pairing of the same machine.
        return browse.hosts.rows.contains { row in
            canonicalHostID(browse, row.saved.id) == entry.runtimeID
                && visibleThreads.contains([row.saved.id, card.workspace_id, card.contextThread].joined(separator: "/"))
        }
    }

    private func banner(_ cue: QuestionCue) -> some View {
        FlowRow(spacing: 8, lineSpacing: 4) {
            Text(cue.text).font(VerdeTheme.ui(14)).textSelection(.enabled)
                .frame(minHeight: 44)
                .accessibilityAddTraits(.isStaticText)
            Button("Answer") {
                self.cue = nil
                answer(cue.items.count == 1 ? cue.items.first?.id : nil)
            }
            .buttonStyle(PrimaryButtonStyle(fullWidth: false, horizontalPadding: 14))
            .accessibilityIdentifier("needs-you-cue-answer")
            Button("Dismiss") { self.cue = nil }
                .buttonStyle(TonalButtonStyle(fullWidth: false, horizontalPadding: 14))
                .accessibilityIdentifier("needs-you-cue-dismiss")
        }
        // Escape closes it only from inside: the screen below keeps its own keys.
        .onKeyPress(.escape) { self.cue = nil; return .handled }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: 420, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(VerdeTheme.warning.opacity(0.6)))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        .padding(.horizontal, 12)
        // Below the navigation bar, whose buttons stay in reach.
        .padding(.top, 52)
        .transition(.opacity)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { self.cue = nil }
        .accessibilityIdentifier("needs-you-cue")
    }
}
