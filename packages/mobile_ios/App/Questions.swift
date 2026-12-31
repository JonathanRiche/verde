import Foundation

struct UserQuestionCard: Decodable, Identifiable, Equatable {
    struct Prompt: Decodable, Identifiable, Equatable {
        struct Option: Decodable, Identifiable, Equatable {
            let id: String
            let label: String
            let description: String?
            let recommended: Bool?
        }

        let id: String
        let question: String
        let kind: String
        let options: [Option]
        let allow_other: Bool?
        let `default`: [String]?

        var multiple: Bool { kind == "multi" }
        var initialSelection: [String] {
            let ids = options.map(\.id).filter { self.default?.contains($0) == true }
            return multiple ? ids : Array(ids.prefix(1))
        }
    }

    struct Answer: Codable, Equatable {
        let id: String
        let selected: [String]?
        var other: String?
        var text: String?
    }

    /// The conversation that asked, before the card moved to its companion. Absent for a private chat.
    struct Source: Decodable, Equatable {
        var workspace_id: String? = nil
        var workspace_label: String? = nil
        var thread_id: String? = nil
        var title: String? = nil
        var runtime_id: String? = nil
    }

    /// What the host offers to remember when this card is delegated. Only `label` and `preview` are
    /// shown; the scope goes back unchanged.
    struct Remember: Decodable, Equatable {
        var companion_id: String? = nil
        /// Empty means the card's own host.
        var runtime_id: String? = nil
        var workspace_id: String? = nil
        var workspace_label: String? = nil
        var decision_type: String? = nil
        var label: String? = nil
        var preview: String? = nil
    }

    let id: String
    let thread_id: String
    let workspace_id: String
    let turn_id: String
    let title: String
    let status: String
    let questions: [Prompt]
    let answers: [Answer]?

    var ask: String?
    var why: String?
    var companion_id: String?
    var companion_name: String?
    var companion_thread_id: String?
    var context_message_id: String?
    var actions: [String]?
    // `companion.delegation.v1` hosts add these; everything works without them.
    var created_at_ms: Int64? = nil
    var updated_at_ms: Int64? = nil
    /// `companion`, `crew` (passed on by its companion) or `chat`.
    var origin: String? = nil
    var source: Source? = nil
    var decision_type: String? = nil
    var escalation_reason: String? = nil
    /// Listed and counted, never announced.
    var quiet: Bool? = nil
    var remember: Remember? = nil
    /// `user` or `companion` once resolved.
    var decided_by: String? = nil

    var open: Bool { status == "open" }
    var companionID: String? { nonempty(companion_id) }
    var companionName: String? { nonempty(companion_name) }
    var contextThread: String { nonempty(companion_thread_id) ?? thread_id }
    var contextMessage: String? { nonempty(context_message_id) }
    var request: String? { nonempty(ask) }
    var explanation: String? { nonempty(why) }
    var heading: String { nonempty(title) ?? "Your input is needed" }
    var createdAt: Int64? { created_at_ms.flatMap { $0 > 0 ? $0 : nil } }
    /// "Shovel Builder · Level design": where the question came from, without its owner.
    var place: String? {
        let parts = [nonempty(source?.workspace_label), nonempty(source?.title)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    /// Who asks: the companion, else the chat.
    var asker: String { companionName ?? nonempty(source?.title) ?? "A chat" }

    /// The scope to remember, exactly as offered; nil unless the offer is whole. An empty
    /// `runtime_id` is this host and still a valid offer.
    var rememberScope: QuestionRemember? {
        guard let workspace = remember?.workspace_id, !workspace.isEmpty,
              let type = remember?.decision_type, !type.isEmpty, rememberPreview != nil else { return nil }
        return QuestionRemember(runtime_id: remember?.runtime_id ?? "", workspace_id: workspace, decision_type: type)
    }
    /// "Moss · Shovel Builder · gameplay defaults".
    var rememberPreview: String? { nonempty(remember?.preview) }

    var decidedByCompanion: Bool { status == "resolved" && decided_by == "companion" }
    /// "Moss decided", or how the user's own answer reads.
    var answeredLabel: String { decidedByCompanion ? (companionName ?? "Your companion") + " decided" : "Answered" }
    /// The settled card's one line.
    var settledLine: String {
        let summary = questions.map { self.summary(for: $0) }.filter { !$0.isEmpty }.joined(separator: " · ")
        return heading + " · " + answeredLabel + (summary.isEmpty ? "" : ": " + summary)
    }

    private func nonempty(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    enum Action: String, CaseIterable {
        case snooze, dismiss, delegate
        var status: String {
            switch self {
            case .snooze: return "snoozed"
            case .dismiss: return "dismissed"
            case .delegate: return "delegated"
            }
        }
        func label(companion: String?) -> String {
            switch self {
            case .snooze: return "Snooze"
            case .dismiss: return "Dismiss"
            case .delegate: return "Let " + (companion ?? "your companion") + " decide"
            }
        }
    }

    var supportedActions: [Action] {
        guard open else { return [] }
        return Action.allCases.filter { actions?.contains($0.rawValue) == true }
    }

    func accepts(_ result: Self, action: Action?) -> Bool {
        result.id == id && result.workspace_id == workspace_id && result.thread_id == thread_id &&
            result.turn_id == turn_id && result.status == (action?.status ?? "resolved")
    }

    func summary(for prompt: Prompt) -> String {
        guard let answer = answers?.first(where: { $0.id == prompt.id }) else { return "Closed" }
        let labels = (answer.selected ?? []).map { id in prompt.options.first { $0.id == id }?.label ?? id }
        return (labels + [answer.other, answer.text].compactMap { $0 }).joined(separator: ", ")
    }
}

private func isQuestionTool(_ row: ChatRow) -> Bool {
    guard let title = row.tool?.title else { return false }
    return title.contains("ask_user") || title.contains("record_decision") || title.contains("answer_question")
}

private func turnPrefixOf(_ messageID: String) -> String? {
    if messageID.hasPrefix("turn:") && messageID.hasSuffix(":user") {
        return String(messageID.dropLast("user".count))
    }
    if !messageID.hasPrefix("turn:") && messageID.hasSuffix(":user") {
        return "turn:" + String(messageID.dropLast("user".count))
    }
    return nil
}

/// The question feed covers the entire thread, while the transcript may only contain one page.
/// Index rendered messages and groups so an off-page answer cannot fall through to the live tail.
func resolvedQuestionsByItem(_ cards: [UserQuestionCard], items: [TranscriptItem],
                             hidden: Set<String> = []) -> [String: [UserQuestionCard]] {
    guard cards.contains(where: { $0.status == "resolved" }) else { return [:] }
    var sources: [String: String] = [:]
    var prompts: [String: String] = [:]
    var asks: [(message: String, item: String)] = []
    var rendered: [(message: String, item: String, isTool: Bool)] = []
    var delegated: [String: String] = [:]
    for item in items where !hidden.contains(item.id) {
        let rows: [ChatRow]
        switch item {
        case .message(let row), .tool(let row), .childNotification(let row, _),
             .routine(let row), .decisionResolved(let row, _), .think(let row), .diff(let row), .notice(let row), .usage(let row, _):
            rows = [row]
        case .delegation(let row, let event):
            // Last resort: the answer stands where the decision was handed over.
            if !event.decision_id.isEmpty { delegated[event.decision_id] = item.id }
            rows = [row]
        case .toolGroup(let group, _), .background(let group), .crewExchange(_, let group):
            rows = group
        default: continue
        }
        for row in rows {
            let message = row.message_id ?? row.id
            let questionTool = isQuestionTool(row)
            sources[row.id] = item.id
            sources[message] = item.id
            rendered.append((message, item.id, questionTool))
            if row.role == "user" { prompts[message] = item.id }
            if questionTool { asks.append((message, item.id)) }
        }
    }
    var result: [String: [UserQuestionCard]] = [:]
    for card in cards where card.status == "resolved" {
        let anchor: String?
        if let source = card.contextMessage {
            if let direct = sources[source] {
                anchor = direct
            } else if let prefix = turnPrefixOf(source) {
                let sameTurn = rendered.filter { $0.message.hasPrefix(prefix) }
                anchor = sameTurn.last { $0.isTool }?.item ?? sameTurn.last?.item
            } else {
                anchor = nil
            }
        } else {
            let byTurn: String?
            if !card.turn_id.isEmpty {
                let turn = "turn:" + card.turn_id + ":"
                byTurn = asks.last { $0.message.hasPrefix(turn) }?.item
                    ?? prompts[turn + "user"] ?? prompts[card.turn_id + ":user"]
            } else {
                byTurn = nil
            }
            if let byTurn {
                anchor = byTurn
            } else if let companionThread = card.companion_thread_id, !companionThread.isEmpty, !card.id.isEmpty {
                let reviewPrefix = "turn:child-event:question:review:\(card.id):"
                let reviewTurn = rendered.filter { $0.message.hasPrefix(reviewPrefix) }
                anchor = reviewTurn.last { $0.isTool }?.item ?? reviewTurn.last?.item
            } else {
                anchor = nil
            }
        }
        if let anchor = anchor ?? delegated[card.id] { result[anchor, default: []].append(card) }
    }
    return result
}

/// Only explicit defaults start selected. A recommendation is a hint, never consent.
struct QuestionDraft {
    struct Field {
        var selected: [String]
        var other = false
        var text = ""

        mutating func choose(_ option: String, multiple: Bool) {
            if multiple {
                if selected.contains(option) { selected.removeAll { $0 == option } }
                else { selected.append(option) }
            } else {
                selected = [option]
                other = false
            }
        }

        mutating func chooseOther(multiple: Bool) {
            if !multiple { selected = [] }
            other.toggle()
        }

        func answer(_ prompt: UserQuestionCard.Prompt) -> UserQuestionCard.Answer? {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if (prompt.kind == "text" || other) && value.utf8.count > 1600 { return nil }
            if prompt.kind == "text" {
                return value.isEmpty ? nil : .init(id: prompt.id, selected: [], text: value)
            }
            guard ["single", "multi", "yes_no"].contains(prompt.kind),
                  !other || (prompt.allow_other == true && !value.isEmpty),
                  !selected.isEmpty || other,
                  prompt.multiple || selected.count + (other ? 1 : 0) == 1,
                  selected.allSatisfy({ id in prompt.options.contains { $0.id == id } }) else { return nil }
            return .init(id: prompt.id, selected: selected, other: other ? value : nil)
        }
    }

    var fields: [String: Field] = [:]

    init(_ card: UserQuestionCard) {
        for prompt in card.questions { fields[prompt.id] = Field(selected: prompt.initialSelection) }
    }

    func answers(for card: UserQuestionCard) -> [UserQuestionCard.Answer]? {
        guard card.open, !card.questions.isEmpty else { return nil }
        let result = card.questions.compactMap { fields[$0.id]?.answer($0) }
        return result.count == card.questions.count ? result : nil
    }
}

/// A notification can name a choice, but only a fresh matching form can authorize it.
struct QuickAnswer: Equatable, Sendable {
    let workspace: String
    let thread: String
    let turn: String
    let cardID: String
    let promptID: String
    let optionID: String
    let expires: ContinuousClock.Instant

    func answer(for card: UserQuestionCard) -> UserQuestionCard.Answer? {
        guard ContinuousClock.now < expires, card.open, card.id == cardID,
              card.workspace_id == workspace, card.thread_id == thread, card.turn_id == turn,
              card.questions.count == 1, let prompt = card.questions.first, prompt.id == promptID,
              ["single", "yes_no"].contains(prompt.kind),
              prompt.options.contains(where: { $0.id == optionID }) else { return nil }
        return .init(id: prompt.id, selected: [optionID])
    }
}

/// A details hand-off is scoped to a paired session and never carries child chat content.
struct QuestionContext: Equatable {
    let thread: String
    let workspace: String
    let message: String
    let nonce = UUID()

    init?(_ card: UserQuestionCard) {
        guard let message = card.contextMessage else { return nil }
        self.message = message
        thread = card.contextThread
        workspace = card.workspace_id
    }
}

/// Why an answer didn't go through. The card stays open in both cases.
enum QuestionFailure: Equatable {
    /// The answer may not have arrived.
    case unconfirmed
    /// What would be remembered changed since the user read it: nothing was answered or remembered.
    case scopeChanged

    var text: String {
        switch self {
        case .unconfirmed: return "Couldn’t confirm the change. Check the request and try again."
        case .scopeChanged: return "What would be remembered has changed. Nothing was sent. Check the choice again."
        }
    }

    /// Codes a host gives for a card that is no longer open, or doesn't allow this right now; only
    /// a fresh list tells which.
    static let maybeAnswered: Set<String> = ["invalid_state", "resource_not_found", "not_found", "conflict", "already_answered"]
}
