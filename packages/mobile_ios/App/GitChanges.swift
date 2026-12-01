import SwiftUI

struct GitChatControls: View {
    let browse: BrowseModel
    let workspace: String
    let thread: String
    let model: GitChangesModel?
    @Environment(\.adaptive) private var adaptive
    @Environment(\.openURL) private var openURL
    /// Phones keep the header for the companion and the menu: the git actions move into the
    /// chat's "⋯" menu (`GitMenuItems`) and only the sheets and dialogs stay mounted here.
    private var inline: Bool { adaptive.inlineGit }
    private func hasActions(_ model: GitChangesModel) -> Bool {
        model.commitCount > 0 || model.ahead > 0 || model.notice != nil || model.prOffer != nil
    }
    private var controls: some View {
        Group {
            if let model {
                if inline && hasActions(model) {
                    button(model).modifier(GitPresentations(model: model))
                } else {
                    Color.clear.frame(width: 0, height: 0).modifier(GitPresentations(model: model))
                }
            }
        }
    }
    private func button(_ model: GitChangesModel) -> some View {
                    HStack(spacing: 0) {
                        Button {
                            Task {
                                if model.prPrimary, let offer = model.prOffer { await openPullRequest(model, offer) }
                                else if model.commitCount == 0 && model.ahead > 0 { await model.push() }
                                else { await model.begin(push: model.defaultPush, quick: model.canCommit) }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(model.canCommit ? model.label : "Changes").lineLimit(1)
                                if !model.prPrimary && (model.change != nil || model.workspaceFiles != nil) { Text("\(model.commitCount)").monospacedDigit() }
                                if let change = model.change, change.additions + change.deletions > 0 {
                                    Text("+\(change.additions)").monospacedDigit().foregroundStyle(VerdeTheme.accent)
                                    Text("−\(change.deletions)").monospacedDigit().foregroundStyle(VerdeTheme.danger)
                                }
                            }.padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
                        }.disabled(model.busy)
                        if model.canCommit {
                            Divider().frame(height: 18)
                            Menu { GitMenuItems(model: model) } label: { Image(systemName: "chevron.down").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()).accessibilityLabel("Git actions") }
                            .disabled(model.busy)
                        }
                    }.font(VerdeTheme.ui(11, bold: true))
                        .foregroundStyle((model.change?.attention ?? 0) > 0 ? VerdeTheme.warning : VerdeTheme.text)
                        .modifier(ToolbarChrome())
    }
    var body: some View {
        controls
        .onChange(of: browse.session?.store.snapshots["operations"]) { _, _ in Task { await model?.refresh() } }
        .onChange(of: browse.session?.row?.phase) { _, _ in Task { await catalogChanged() } }
        .onChange(of: browse.session?.store.snapshots["workspaces"]) { _, _ in
            Task { await catalogChanged() }
        }
        .onChange(of: browse.session?.store.snapshots["git_review"]) { _, _ in Task { await model?.refresh() } }
        .onChange(of: browse.session?.store.snapshots["git_status"]) { _, _ in Task { await model?.refresh() } }
        .onChange(of: browse.session?.store.snapshots["git_pull_request"]) { _, _ in Task { await model?.refreshPullRequest() } }
        .onChange(of: workspaceSnapshots) { _, _ in Task { await model?.refresh() } }
    }
    private func openPullRequest(_ model: GitChangesModel, _ offer: GitPrOffer) async {
        if let url = pullRequestURL(offer.url) { openURL(url) } else { await model.openPullRequest(offer.root) }
    }
    /// The workspace's git summary and changes publications, as one value to watch.
    private var workspaceSnapshots: [Data?] {
        let store = browse.session?.store
        return [store?.snapshots["git_summary:" + workspace], store?.snapshots["workspace_changes:" + workspace]]
    }
    private func catalogChanged() async {
        let workspaceValue = browse.session?.store.workspaces?.data?.items.first { $0.workspace_id == workspace }
        let available = workspaceValue?.threads.contains { $0.thread_id == thread } == true
        await model?.catalog(available: available, connected: browse.session?.row?.phase == "ready" && browse.session?.store.synced == true)
    }

}

/// The commit sheet, push picker and main-branch confirmation, wherever the controls render.
private struct GitPresentations: ViewModifier {
    let model: GitChangesModel
    func body(content: Content) -> some View {
        content
            .accessibleSheet(isPresented: Binding(get: { model.sheet }, set: { if $0 { model.sheet = true } else { model.dismissSheet() } })) { GitCommitSheet(model: model) }
            .confirmationDialog("Push repository", isPresented: Binding(get: { model.choosePush }, set: { model.choosePush = $0 })) {
                ForEach(model.repos.filter { $0.has_remote && $0.ahead > 0 }, id: \.root) { repo in
                    Button("\(repo.name) · ↑\(repo.ahead)") { Task { await model.push(root: repo.root) } }
                }
            }
            .alert("Commit & push to \(model.mainBranch ?? "main")?", isPresented: Binding(get: { model.confirmMain }, set: { model.confirmMain = $0 })) {
                Button("Abort", role: .cancel) {}
                Button("Commit & push to \(model.mainBranch ?? "main")") { Task { await model.commit(push: true) } }
                Button("Create branch & continue") { Task { await model.commit(push: true, newBranch: true) } }
            } message: { Text("\(model.count) files · \(model.finalMessage.components(separatedBy: .newlines).first ?? "")") }
            .modifier(GitPullRequestPresentation(model: model))
    }
}

/// The Create pull request sheet, wherever a git model's controls or toast render.
struct GitPullRequestPresentation: ViewModifier {
    let model: GitChangesModel?
    func body(content: Content) -> some View {
        content
            .accessibleSheet(isPresented: Binding(get: { model?.prSheet == true }, set: { open in
                if !open, let model, model.prSheet { Task { await model.closePullRequest() } }
            })) {
                if let model { GitPullRequestSheet(model: model) }
            }
    }
}

/// Commit, push and pull-and-push: the split button's menu, and a section of the chat's "⋯" menu
/// on phones.
struct GitMenuItems: View {
    let model: GitChangesModel
    @Environment(\.openURL) private var openURL
    var body: some View {
        if model.canCommit {
            Button(model.commitCount > 0 ? "Commit… (\(model.commitCount))" : "Commit…") { Task { await model.begin(push: false) } }
            Button("Commit & push") { Task { await model.begin(push: true, quick: true) } }
        } else if model.commitCount > 0 {
            Button("Changes (\(model.commitCount))") { Task { await model.begin(push: model.defaultPush, quick: false) } }
        }
        if model.ahead > 0 { Button("Push") { Task { await model.push() } } }
        ForEach(model.rejectedRoots, id: \.self) { root in
            Button("Pull & push · \(URL(fileURLWithPath: root).lastPathComponent)") { Task { await model.pullPush(root) } }
        }
        if let offer = model.prOffer {
            Button(offer.url != nil ? "Open pull request" : "Create pull request…") {
                if let url = pullRequestURL(offer.url) { openURL(url) } else { Task { await model.openPullRequest(offer.root) } }
            }
            .accessibilityIdentifier("git-menu-pr")
        }
    }
}

struct GitCommitSheet: View {
    @Bindable var model: GitChangesModel
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Review this chat’s changes before committing.").foregroundStyle(VerdeTheme.muted)
                    if model.view?.loading == true { ProgressView("Reviewing changes…") }
                    if let review = model.review {
                        if review.turn_running { Label("Frozen snapshot · this chat is still working", systemImage: "snowflake").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning) }
                        if !model.canCommit { Text("This device can review changes. Chat or Full access is required to commit.").font(VerdeTheme.ui(13)) }
                        ForEach(review.repos, id: \.root) { repo in
                            VStack(alignment: .leading, spacing: 5) {
                                Text("BRANCH").font(VerdeTheme.ui(10, bold: true))
                                Label(repo.branch ?? "Detached HEAD", systemImage: "arrow.triangle.branch").font(VerdeTheme.ui(14, bold: true))
                                Text(repo.name).font(VerdeTheme.ui(12))
                                if repo.is_default_branch || ["main", "master"].contains(repo.branch ?? "") {
                                    Text("You're committing to the default branch")
                                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                                .background((repo.is_default_branch || ["main", "master"].contains(repo.branch ?? "") ? VerdeTheme.warning : VerdeTheme.muted).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                            ForEach(repo.files, id: \.path) { file in fileRow(repo, file) }
                        }
                        HStack {
                            Text("\(model.count) selected \(model.count == 1 ? "file" : "files")")
                            Spacer()
                            Text("+\(model.totals.0)").foregroundStyle(VerdeTheme.accent)
                            Text("−\(model.totals.1)").foregroundStyle(VerdeTheme.danger)
                        }.font(VerdeTheme.ui(12))
                        if model.canCommit {
                            HStack {
                                Text("Commit message").font(VerdeTheme.ui(13, bold: true))
                                Spacer()
                                if model.view?.message_state == "loading" { ProgressView() }
                                Button { Task { await model.generate() } } label: { Image(systemName: "arrow.clockwise").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }.accessibilityLabel("Regenerate commit message").disabled(model.view?.message_state == "loading")
                            }
                            TextField(model.generated.isEmpty ? "Generate or enter a commit message" : model.generated, text: $model.message, axis: .vertical)
                                .lineLimit(2...5).padding(12).background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 10))
                                .accessibilityIdentifier("git-commit-message")
                        }
                    }
                    if let notice = model.notice { Text(notice).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.warning) }
                    if model.canCommit && model.view?.can_retry == true { Button("Check original operation") { Task { await model.retry() } } }
                }.padding(18)
            }
            .background(VerdeTheme.background)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    GitActionToastCard(model: model)
                    HStack {
                        Button("Cancel") { model.dismissSheet() }.disabled(model.busy)
                        Spacer()
                        if model.canCommit {
                            Button(model.actionTitle(.branch)) { Task { await model.submitSheet(.branch) } }.disabled(!model.canSubmit)
                        }
                    }
                    if model.canCommit {
                        HStack(spacing: 12) {
                            Spacer(minLength: 0)
                            if model.hasRemote {
                                Button(model.actionTitle(model.alternateAction)) { Task { await model.submitSheet(model.alternateAction) } }.disabled(!model.canSubmit)
                            }
                            Button(model.actionTitle(model.primaryAction)) { Task { await model.submitSheet(model.primaryAction) } }
                                .buttonStyle(PrimaryButtonStyle(fullWidth: false)).disabled(!model.canSubmit)
                        }
                    }
                }.font(VerdeTheme.ui(12, bold: true)).padding().background(VerdeTheme.panel)
            }
            .navigationTitle("Commit changes").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(model.allDiffsShown ? "Hide diffs" : "Show diffs") { Task { await model.toggleDiffs() } }.disabled(model.busy) }
        }
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        .tint(VerdeTheme.accent).foregroundStyle(VerdeTheme.text).font(VerdeTheme.ui(14))
        .interactiveDismissDisabled(model.busy)
    }
    @ViewBuilder private func fileRow(_ repo: GitReviewRepo, _ file: GitReviewFile) -> some View {
        let key = GitFileKey(root: repo.root, path: file.path)
        let selected = model.selected.contains(key)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if model.expanded.contains(key) { model.expanded.remove(key) } else { model.expanded.insert(key) }
                } label: {
                    Image(systemName: model.expanded.contains(key) ? "chevron.down" : "chevron.right").frame(width: 28, height: 40)
                }.accessibilityLabel("Show diffs for \(file.path)")
                Button { model.toggleFile(key) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: selected ? (model.hunks[key] == nil ? "checkmark.square.fill" : "minus.square.fill") : "square")
                        VStack(alignment: .leading) {
                            Text(file.path).font(VerdeTheme.mono(11)).lineLimit(2)
                            if file.ownership != "mine" { Text(file.ownership.capitalized).font(VerdeTheme.ui(10)).foregroundStyle(VerdeTheme.warning) }
                        }
                        Spacer(minLength: 4)
                        Text("+\(file.additions)").foregroundStyle(VerdeTheme.accent)
                        Text("−\(file.deletions)").foregroundStyle(VerdeTheme.danger)
                    }.frame(maxWidth: .infinity, minHeight: 40).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!model.canCommit)
                    .accessibilityLabel("Select \(file.path)").accessibilityValue(selected ? (model.hunks[key] == nil ? "Selected" : "Partially selected") : "Not selected")
            }
            if model.expanded.contains(key) {
                if file.hunk_selectable && !file.preview_truncated && !file.binary {
                    ForEach(file.hunks, id: \.index) { hunk in
                        VStack(alignment: .leading) {
                            Toggle(hunk.header, isOn: Binding(get: {
                                model.selected.contains(key) && (model.hunks[key]?.contains(hunk.index) ?? true)
                            }, set: { model.toggleHunk(key, file: file, index: hunk.index, on: $0) })).disabled(!model.canCommit)
                            ScrollView(.horizontal) { Text(hunk.text).textSelection(.enabled) }
                        }.font(VerdeTheme.mono(10))
                    }
                } else {
                    Text("Can only be committed whole").font(VerdeTheme.ui(10)).foregroundStyle(VerdeTheme.muted)
                }
            }
            Divider().overlay(VerdeTheme.border)
        }.opacity(selected ? 1 : 0.65).disabled(model.busy)
    }

}

/// Create pull request (desktop's commit-dialog variant): prepare → branch → base, repository and
/// commits → one editable field (first line title, rest body) filled from the commits, then the
/// model's text unless edited → Create / Create draft → the PR's link with Copy, Share and Open.
/// An open PR is shown instead; the host's one-line errors are shown verbatim and selectable.
struct GitPullRequestSheet: View {
    @Bindable var model: GitChangesModel
    @Environment(\.openURL) private var openURL
    @State private var copiedURL: String?

    var body: some View {
        let view = model.pullRequest
        let phase = view?.state ?? "preparing"
        let creating = phase == "creating"
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(phase == "created" ? "Select the link to copy it, or open it in your browser."
                         : "Opens a pull request on GitHub with the GitHub CLI. The first line is the title; leave the box blank to use the suggested text.")
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                    summary(view, phase: phase)
                    if phase == "created", let result = view?.result {
                        created(result.pull_request.url)
                    } else if phase == "ready" || creating {
                        field(view, locked: creating || view?.pending_draft != nil)
                    }
                    if let error = view?.error, phase == "ready" || creating {
                        Text(error.message).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("pr-error")
                    }
                }
                .padding(18)
            }
            .background(VerdeTheme.background)
            .safeAreaInset(edge: .bottom) { if phase != "created" { actions(view, phase: phase) } }
            .navigationTitle("Create pull request").navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        .tint(VerdeTheme.accent).foregroundStyle(VerdeTheme.text).font(VerdeTheme.ui(14))
        .interactiveDismissDisabled(creating)
        .onChange(of: view?.state) { _, state in
            // Announced like Android's polite live region.
            let current = model.pullRequest
            let text = state == "created" ? current?.headline : state == "failed" ? current?.error?.message : nil
            if let text, !text.isEmpty, UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: text) }
        }
    }

    /// Branch → base, repository and commits; the outcome; or progress / the reason.
    @ViewBuilder private func summary(_ view: GitPrView?, phase: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if phase == "preparing" {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(view?.error?.message ?? "Checking the branch and GitHub…").font(VerdeTheme.ui(14)).foregroundStyle(VerdeTheme.subtle)
                }
            } else if phase == "failed" {
                Text(view?.error?.message ?? "Couldn't prepare a pull request.").font(VerdeTheme.ui(14)).foregroundStyle(VerdeTheme.warning)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("pr-error")
            } else if phase == "created", let result = view?.result {
                Text(view?.headline ?? "").font(VerdeTheme.ui(14, bold: true))
                if !result.pull_request.title.isEmpty {
                    Text(result.pull_request.title).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                }
                if let prepared = view?.prepared {
                    Text("\(prepared.branch) → \(prepared.base) · \(prepared.repository)").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle)
                }
            } else if let prepared = view?.prepared {
                Text("\(prepared.branch) → \(prepared.base)").font(VerdeTheme.ui(14, bold: true)).lineLimit(1).truncationMode(.middle)
                Text("\(prepared.repository) · \(prepared.commits) commit\(prepared.commits == 1 ? "" : "s") ahead")
                    .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                ForEach(Array(prSubjectLines(prepared.subjects).enumerated()), id: \.offset) { _, line in
                    Text(line).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(VerdeTheme.border))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func field(_ view: GitPrView?, locked: Bool) -> some View {
        let writing = view?.message_state == "writing"
        HStack(spacing: 8) {
            Text("Title and description").font(VerdeTheme.ui(13, bold: true))
            Spacer(minLength: 4)
            Text(view?.source_label ?? "").font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle).lineLimit(1)
            if writing { ProgressView() }
            Button { Task { await model.prRegenerate() } } label: {
                Image(systemName: "arrow.clockwise").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Write title and description again")
            .disabled(locked || writing)
        }
        TextField("Title on the first line, then a description", text: $model.prDraft.text, axis: .vertical)
            .lineLimit(4...10).disabled(locked)
            .padding(12).background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityIdentifier("pr-text")
    }

    @ViewBuilder private func created(_ link: String) -> some View {
        Text("Link").font(VerdeTheme.ui(13, bold: true))
        Text(link).font(VerdeTheme.mono(12)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 7))
            .accessibilityIdentifier("pr-url")
        if copiedURL == link {
            Text("Copied pull request link.").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { createdButtons(link) }
            VStack(alignment: .trailing, spacing: 8) { createdButtons(link) }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .font(VerdeTheme.ui(13, bold: true))
    }

    @ViewBuilder private func createdButtons(_ link: String) -> some View {
        Button("Done") { Task { await model.closePullRequest() } }.keyboardShortcut(.cancelAction)
        Button("Copy link") {
            UIPasteboard.general.string = link
            copiedURL = link
            if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: "Copied pull request link.") }
        }
        .accessibilityIdentifier("pr-copy")
        if let url = pullRequestURL(link) {
            ShareLink(item: url) { Text("Share") }.accessibilityIdentifier("pr-share")
            Button("Open in browser") { openURL(url) }
                .buttonStyle(PrimaryButtonStyle(fullWidth: false))
                .accessibilityIdentifier("pr-open")
        }
    }

    private func actions(_ view: GitPrView?, phase: String) -> some View {
        HStack(spacing: 12) {
            Button("Cancel") { Task { await model.closePullRequest() } }.disabled(phase == "creating").keyboardShortcut(.cancelAction)
            Spacer(minLength: 0)
            if phase == "failed" {
                Button("Retry") { Task { await model.prRetry() } }.buttonStyle(PrimaryButtonStyle(fullWidth: false))
            } else if phase == "ready" || phase == "creating" {
                let pending = view?.pending_draft
                let making = view?.creating_draft
                Button(making == true ? "Creating draft…" : pending == true ? "Writing…" : "Create draft") { Task { await model.prCreate(draft: true) } }
                    .disabled(view?.can_create != true)
                    .accessibilityIdentifier("pr-create-draft")
                Button(making == false ? "Creating…" : pending == false ? "Writing…" : "Create pull request") { Task { await model.prCreate(draft: false) } }
                    .buttonStyle(PrimaryButtonStyle(fullWidth: false))
                    .disabled(view?.can_create != true)
                    .accessibilityIdentifier("pr-create")
            }
        }
        .font(VerdeTheme.ui(12, bold: true)).padding().background(VerdeTheme.panel)
    }
}

struct GitThreadDot: View {
    let browse: BrowseModel
    let workspace: String
    let thread: String
    private var summary: GitThreadSummary? {
        guard let data = browse.session?.store.snapshots["git_summary:" + workspace] else { return nil }
        return (try? JSONDecoder().decode(GitSummaryQuery.self, from: data))?.data?.threads.first { $0.local_thread_id == thread }
    }
    var body: some View {
        Group {
            if let summary, summary.files > 0 {
                Circle().fill(summary.attention > 0 ? VerdeTheme.warning : VerdeTheme.accent).frame(width: 6, height: 6).accessibilityLabel("\(summary.files) uncommitted files")
            }
        }.task(id: browse.hostID) {
            guard let session = browse.session else { return }
            await session.start()
            try? await session.host?.send(.git_summary_refresh(EventGitSummaryRefresh(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString, workspace_id: workspace)))
        }
    }
}

struct CommitSettingsSection: View {
    let browse: BrowseModel
    @State private var config: GitConfigCommitSnapshot?
    var body: some View {
        TitledSection("Commit messages") {
            LabeledContent("Provider", value: ["auto": "Auto", "codex": "Codex", "claude": "Claude", "cursor": "Cursor", "opencode": "OpenCode"][config?.commit_message_provider ?? "auto"] ?? "Auto")
            LabeledContent("Model", value: config?.commit_message_model ?? "Auto (provider’s fast model)")
            LabeledContent("Default action", value: config?.commit_default_action == "commit_and_push" ? "Commit & push" : "Commit")
            Text("Change on your computer").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
        }.task {
            guard let host = browse.session?.host, let data = try? await host.query("git_review") else { return }
            config = (try? JSONDecoder().decode(GitReviewQuery.self, from: data))?.data?.config
        }
    }
}
