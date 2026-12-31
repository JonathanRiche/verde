import SwiftUI

// "Delegated to Moss · Map size": the user left a decision to a companion. The core marks such rows
// (`ChatRow.system_event`, by the host's mark or the whole message ID, never by wording) and has
// already replaced the instruction the companion got. The text here is built from the event alone.

/// The delegation a row stands for; nil for every message of a person or a companion. The private
/// review prompts of a companion's crew are not delegations and stay hidden.
func delegationEvent(_ row: ChatRow) -> ChatSystemEvent? {
    guard let event = row.system_event, event.kind == "delegation",
          !(row.message_id ?? row.id).hasPrefix("turn:child-event:question:review:") else { return nil }
    return event
}

/// The one line a delegation shows. An unknown newer state reads as delegated.
func delegationLine(_ event: ChatSystemEvent, state: String? = nil, name: String? = nil) -> String {
    let who = [name, event.companion_name].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    let lead: String
    switch state ?? event.state {
    case "decided": lead = (who ?? "Your companion") + " decided"
    case "returned": lead = (who ?? "Your companion") + " needs your answer"
    case "closed": lead = "Delegation closed"
    default: lead = "Delegated to " + (who ?? "your companion")
    }
    let topic = (event.topic ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return topic.isEmpty ? lead : lead + " · " + topic
}

/// Where the decision stands now. Its card is newer than the stored row.
func delegationState(_ event: ChatSystemEvent, card: UserQuestionCard?) -> String {
    guard let card, card.id == event.decision_id else { return event.state }
    switch card.status {
    case "delegated": return "delegated"
    case "dismissed": return "closed"
    case "resolved": return card.decidedByCompanion ? "decided" : "closed"
    // It waits for the user again; a snoozed card still does.
    case "open", "snoozed": return "returned"
    default: return event.state
    }
}

/// One row per decision: the delegation items not drawn because the settled card is in the
/// transcript, or because a newer line about the same decision is.
func hiddenDelegations(_ items: [TranscriptItem], answers: [String: [UserQuestionCard]]) -> Set<String> {
    var settled = Set(answers.values.joined().map(\.id))
    var hidden = Set<String>()
    for item in items.reversed() {
        guard case .delegation(_, let event) = item, !event.decision_id.isEmpty else { continue }
        if !settled.insert(event.decision_id).inserted { hidden.insert(item.id) }
    }
    return hidden
}

/// Muted, left-aligned and without a bubble, avatar or message actions; the text can be selected.
struct DelegationRow: View {
    let event: ChatSystemEvent
    let feed: QuestionFeed

    var body: some View {
        let state = delegationState(event, card: feed.cards.first { $0.id == event.decision_id })
        let line = delegationLine(event, state: state)
        Text(line)
            .font(VerdeTheme.ui(13))
            .foregroundStyle(VerdeTheme.muted)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .textSelection(.enabled)
            .accessibilityLabel(line)
            .accessibilityIdentifier("delegation-event")
    }
}
