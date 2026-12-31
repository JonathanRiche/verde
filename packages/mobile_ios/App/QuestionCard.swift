import SwiftUI

private struct QuestionDetailsKey: EnvironmentKey {
    static let defaultValue: (String, UserQuestionCard) -> Void = { _, _ in }
}

extension EnvironmentValues {
    var openQuestionDetails: (String, UserQuestionCard) -> Void {
        get { self[QuestionDetailsKey.self] }
        set { self[QuestionDetailsKey.self] = newValue }
    }
}

/// The global feed stays mounted while navigating between lists and companion chats.
struct QuestionInboxes: View {
    let hosts: HostsModel

    var body: some View {
        ForEach(hosts.rows, id: \.saved.id) { row in
            if let session = hosts.session(row.saved.id) {
                QuestionWatcher(session: session, feed: session.questions)
            }
        }
    }
}

struct QuestionWatcher: View {
    let session: PairingModel
    let feed: QuestionFeed
    var workspace: String?
    var thread: String?

    private struct Key: Equatable {
        let session: ObjectIdentifier
        let feed: ObjectIdentifier
        let ready: Bool
        let revision: Int
    }

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .task(id: Key(session: ObjectIdentifier(session), feed: ObjectIdentifier(feed),
                          ready: session.questionsReady, revision: session.questionRevision)) {
                if session.row?.auth_state != "paired" || isCompanionHostRevoked(session.row) ||
                    (session.row?.phase == "ready" && !session.supportsQuestions) {
                    feed.reset()
                    return
                }
                await feed.watch(session, workspace: workspace, thread: thread)
            }
    }
}

/// Compact settled answered row for `[Verde decision resolved: ...]` continuation wake prompts.
struct DecisionResolvedRow: View {
    let resolved: ResolvedDecisionPrompt

    var body: some View {
        Group {
            if resolved.answers.count <= 1 {
                let value = resolved.answers.first.flatMap { $0.isEmpty ? nil : $0 } ?? "Resolved"
                Label("\(resolved.title) · Answered: \(value)", systemImage: "checkmark.circle")
                    .lineLimit(2)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Label("\(resolved.title) · Answered:", systemImage: "checkmark.circle")
                        .lineLimit(2)
                    ForEach(Array(resolved.answers.enumerated()), id: \.offset) { _, choice in
                        Text("· \(choice)")
                            .lineLimit(2)
                            .padding(.leading, 16)
                    }
                }
            }
        }
        .font(VerdeTheme.ui(13))
        .foregroundStyle(VerdeTheme.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .textSelection(.enabled)
    }
}

struct QuestionCardView: View {
    let card: UserQuestionCard
    let session: PairingModel
    let feed: QuestionFeed
    let source: String?
    /// Outside its own conversation the card says where it came from and how old it is.
    let showsPlace: Bool
    let detailsTitle: String
    let details: (() -> Void)?
    @State private var draft: QuestionDraft
    @State private var expanded = false
    /// "Let <companion> decide" is being confirmed. The box starts empty every time.
    @State private var confirming = false
    @State private var remembering = false

    init(card: UserQuestionCard, session: PairingModel, feed: QuestionFeed, source: String? = nil,
         showsPlace: Bool = false, detailsTitle: String = "View details", details: (() -> Void)? = nil) {
        self.source = source
        self.showsPlace = showsPlace
        self.detailsTitle = detailsTitle
        self.details = details
        self.card = card
        self.session = session
        self.feed = feed
        _draft = State(initialValue: QuestionDraft(card))
    }

    var body: some View {
        if card.open {
            form
        } else {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(card.questions) { prompt in
                        Text(prompt.question).font(VerdeTheme.ui(14, bold: true))
                        Text(card.summary(for: prompt)).font(VerdeTheme.ui(14))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            } label: {
                Label(card.settledLine, systemImage: "checkmark.circle")
                    .lineLimit(2).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
            }
        }
    }

    private var form: some View {
        let answers = draft.answers(for: card)
        let sending = session.questions.sending.contains(card.id)
        let canSend = session.canAnswerQuestions && !feed.stale
        return VStack(alignment: .leading, spacing: 12) {
            origin
            Label(card.heading, systemImage: "questionmark.bubble")
                .font(VerdeTheme.ui(16, bold: true)).foregroundStyle(VerdeTheme.warning)
                .textSelection(.enabled).accessibilityAddTraits(.isHeader)
            if let ask = card.request, ask != card.heading {
                Text(ask).font(VerdeTheme.ui(15)).textSelection(.enabled)
            }
            if let why = card.explanation {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Why").font(VerdeTheme.ui(12, bold: true))
                    Text(why).font(VerdeTheme.ui(14)).textSelection(.enabled)
                }
                .foregroundStyle(VerdeTheme.muted)
            }
            ForEach(card.questions) { prompt in
                QuestionField(prompt: prompt, showPrompt: prompt.question != card.request && prompt.question != card.heading, field: Binding(
                    get: { draft.fields[prompt.id] ?? .init(selected: prompt.initialSelection) },
                    set: { draft.fields[prompt.id] = $0 }
                ))
            }
            if session.questions.failed.contains(card.id) {
                Text((session.questions.failures[card.id] ?? .unconfirmed).text)
                    .foregroundStyle(VerdeTheme.danger).textSelection(.enabled)
            }
            if feed.stale {
                Text("This may be out of date. You can answer once it has refreshed.")
                    .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
            }
            Button(sending ? "Sending…" : "Submit") {
                if let answers { feed.submit(card, answers: answers, session: session) }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(answers == nil || !canSend)
            if !card.supportedActions.isEmpty {
                Divider().overlay(VerdeTheme.border)
                QuestionActionRow(actions: card.supportedActions, companion: card.companionName) { action in
                    if action == .delegate, offersRemember { confirming.toggle(); remembering = false }
                    else { feed.submit(card, action: action, session: session) }
                }
                .disabled(!canSend)
                if confirming, offersRemember, let preview = card.rememberPreview {
                    DelegateConfirm(title: UserQuestionCard.Action.delegate.label(companion: card.companionName), preview: preview,
                                    remember: $remembering, canSend: canSend) {
                        feed.submit(card, action: .delegate, remember: remembering ? card.rememberScope : nil, session: session)
                    } cancel: {
                        confirming = false
                        remembering = false
                    }
                }
            }
            if let details {
                Button(detailsTitle, action: details)
                    .font(VerdeTheme.ui(14)).buttonStyle(.borderless).frame(minHeight: 44)
            }
        }
        .disabled(sending)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.assistant, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.warning))
        .accessibilityIdentifier("question-card")
        // A different offer is a different question; an earlier tick doesn't answer it.
        .onChange(of: card.remember) { _, _ in remembering = false }
        .onChange(of: session.questions.failures[card.id]) { _, failure in if failure != nil { remembering = false } }
    }

    /// The box needs the host's offer and a host that keeps preferences; without them the companion
    /// decides this one question at once.
    private var offersRemember: Bool { session.supportsDelegation && card.rememberScope != nil && card.supportedActions.contains(.delegate) }

    /// "Moss · Shovel Builder · Level design · 5 min ago · Studio", as far as the host says.
    @ViewBuilder private var origin: some View {
        if showsPlace, let created = card.createdAt {
            TimelineView(.periodic(from: .now, by: relativeTimeRefresh)) { context in
                originText(age: agoLabel(created, Int64(context.date.timeIntervalSince1970 * 1000)))
            }
        } else {
            originText(age: nil)
        }
    }

    @ViewBuilder private func originText(age: String?) -> some View {
        if let line = rowSubtitle([card.companionName, showsPlace ? card.place : nil, age, source]) {
            Text(line).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
        }
    }
}

/// "Let Moss decide", once a preference can be remembered with it. Without the tick only this one
/// question is given away.
struct DelegateConfirm: View {
    let title: String
    let preview: String
    @Binding var remember: Bool
    let canSend: Bool
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $remember) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remember for similar decisions").font(VerdeTheme.ui(14))
                    Text(preview).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                }
            }
            .tint(VerdeTheme.accent)
            .frame(minHeight: 44)
            .accessibilityLabel("Remember for similar decisions")
            .accessibilityHint(preview)
            .accessibilityIdentifier("question-remember")
            FlowRow(spacing: 8, lineSpacing: 8) {
                Button(title, action: confirm)
                    .buttonStyle(PrimaryButtonStyle(fullWidth: false, horizontalPadding: 12))
                    .disabled(!canSend)
                    .accessibilityIdentifier("question-delegate-confirm")
                Button("Cancel", action: cancel)
                    .buttonStyle(TonalButtonStyle(fullWidth: false))
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(VerdeTheme.border))
        .accessibilityElement(children: .contain)
    }
}

/// Snooze, Dismiss and "Let <companion> decide", mirroring Android's `FlowRow` of `TextButton`s:
/// text buttons with 8-point side padding, 4 points apart, in one row while they fit. Only a
/// button that would overflow moves to the next line, so larger Dynamic Type wraps one action at
/// a time down to a stack.
struct QuestionActionRow: View {
    let actions: [UserQuestionCard.Action]
    let companion: String?
    let submit: (UserQuestionCard.Action) -> Void

    var body: some View {
        FlowRow(spacing: 4) {
            ForEach(actions, id: \.rawValue) { action in
                Button { submit(action) } label: {
                    Text(action.label(companion: companion))
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, 8).frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless).tint(VerdeTheme.accent)
                .font(VerdeTheme.ui(14, bold: true))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

/// Places children left to right and starts a new line only for a child that would overflow,
/// like Compose's `FlowRow`. Each child gets its ideal width; one wider than the row is offered
/// the row's width so its label wraps instead of clipping.
struct FlowRow: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat = 0

    private struct Line {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = arrange(proposal.width, subviews)
        let height = lines.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(lines.count - 1, 0))
        // Claim a finite proposed width so placement arranges with the same limit it measured.
        if let width = proposal.width, width.isFinite { return CGSize(width: width, height: height) }
        return CGSize(width: lines.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in arrange(bounds.width, subviews) {
            var x = bounds.minX
            for item in line.items {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (line.height - item.size.height) / 2),
                                           anchor: .topLeading, proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += line.height + lineSpacing
        }
    }

    private func arrange(_ limit: CGFloat?, _ subviews: Subviews) -> [Line] {
        let available = limit ?? .infinity
        var lines: [Line] = []
        var line = Line()
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            if size.width > available {
                size = subviews[index].sizeThatFits(ProposedViewSize(width: available, height: nil))
            }
            if !line.items.isEmpty && line.width + spacing + size.width > available {
                lines.append(line)
                line = Line()
            }
            line.width += (line.items.isEmpty ? 0 : spacing) + size.width
            line.height = max(line.height, size.height)
            line.items.append((index: index, size: size))
        }
        if !line.items.isEmpty { lines.append(line) }
        return lines
    }
}

private struct QuestionField: View {
    let prompt: UserQuestionCard.Prompt
    let showPrompt: Bool
    @Binding var field: QuestionDraft.Field

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showPrompt { Text(prompt.question).font(VerdeTheme.ui(15, bold: true)).textSelection(.enabled) }
            if prompt.multiple {
                Text("Select all that apply").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
            }
            ForEach(prompt.options) { option in
                choice(option.label, detail: option.description, recommended: option.recommended == true,
                       selected: field.selected.contains(option.id)) {
                    field.choose(option.id, multiple: prompt.multiple)
                }
            }
            if prompt.allow_other == true {
                choice("Other…", selected: field.other) { field.chooseOther(multiple: prompt.multiple) }
            }
            if prompt.kind == "text" || field.other {
                TextField("Your answer", text: $field.text, axis: .vertical)
                    .lineLimit(1...6).textFieldStyle(.roundedBorder).accessibilityLabel(prompt.question)
                if field.text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > 1600 {
                    Text("Shorten your answer to 1,600 bytes.").foregroundStyle(VerdeTheme.danger).textSelection(.enabled)
                }
            }
        }
    }

    private func choice(_ label: String, detail: String? = nil, recommended: Bool = false,
                        selected: Bool, action: @escaping () -> Void) -> some View {
        let symbol = prompt.multiple ? (selected ? "checkmark.square.fill" : "square")
            : (selected ? "largecircle.fill.circle" : "circle")
        return Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol).foregroundStyle(selected ? VerdeTheme.accent : VerdeTheme.muted)
                VStack(alignment: .leading, spacing: 3) {
                    Text(label).font(VerdeTheme.ui(15))
                    if recommended {
                        Text("Recommended").font(VerdeTheme.ui(12, bold: true)).foregroundStyle(VerdeTheme.accent)
                            .padding(.horizontal, 6).background(VerdeTheme.accent.opacity(0.12), in: Capsule())
                    }
                    if let detail { Text(detail).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted) }
                }
            }
            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
