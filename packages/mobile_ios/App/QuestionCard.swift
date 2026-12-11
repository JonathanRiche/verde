import SwiftUI

/// Runs only while the corresponding list or chat is on screen.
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
                if session.row?.auth_state != "paired" { feed.reset(); return }
                await feed.watch(session, workspace: workspace, thread: thread)
            }
    }
}

struct QuestionCardView: View {
    let card: UserQuestionCard
    let session: PairingModel
    let feed: QuestionFeed
    @State private var draft: QuestionDraft
    @State private var expanded = false

    init(card: UserQuestionCard, session: PairingModel, feed: QuestionFeed) {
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
                Label(card.title + " · " + card.questions.map { card.summary(for: $0) }.joined(separator: " · "),
                      systemImage: "checkmark.circle")
                    .lineLimit(1).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
            }
        }
    }

    private var form: some View {
        let answers = draft.answers(for: card)
        let sending = feed.sending.contains(card.id)
        return VStack(alignment: .leading, spacing: 12) {
            Label(card.title, systemImage: "questionmark.bubble")
                .font(VerdeTheme.ui(16, bold: true)).foregroundStyle(VerdeTheme.warning)
                .textSelection(.enabled).accessibilityAddTraits(.isHeader)
            ForEach(card.questions) { prompt in
                QuestionField(prompt: prompt, field: Binding(
                    get: { draft.fields[prompt.id] ?? .init(selected: prompt.initialSelection) },
                    set: { draft.fields[prompt.id] = $0 }
                ))
            }
            if feed.failed.contains(card.id) {
                Text("Couldn’t confirm your answer. Check the choices and try again.")
                    .foregroundStyle(VerdeTheme.danger).textSelection(.enabled)
            }
            Button(sending ? "Sending…" : "Submit") {
                if let answers { feed.submit(card, answers: answers, session: session) }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(answers == nil || !session.questionsReady || session.row?.scopes.contains("chat:write") != true)
        }
        .disabled(sending)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.assistant, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.warning))
        .accessibilityIdentifier("question-card")
    }
}

private struct QuestionField: View {
    let prompt: UserQuestionCard.Prompt
    @Binding var field: QuestionDraft.Field

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(prompt.question).font(VerdeTheme.ui(15, bold: true)).textSelection(.enabled)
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
