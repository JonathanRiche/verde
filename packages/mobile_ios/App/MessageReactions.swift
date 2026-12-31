import SwiftUI

/*
 * R8: message reactions and the companion chat's compact live status.
 *
 * Reactions come from client_core `ChatRow.reactions` and are sent as `chat_react`; the core
 * applies them optimistically, rolls back on failure and tails live `reaction` updates.
 */

// MARK: - Reactions

/// Who reacted: the user (`kind: "user"`) or a companion (`kind: "companion"`).
struct MessageReactor: Decodable, Equatable {
    var kind: String
    var companion_id: String?
    var name: String?
}

/// One emoji on a message (wire: `{emoji, count, mine, reactors}`).
struct MessageReaction: Decodable, Equatable, Identifiable {
    var emoji: String
    var count: Int
    var mine: Bool
    var reactors: [MessageReactor]
    var id: String { emoji }
}

/// client_core handles `chat_react` and sends `ChatRow.reactions`.
let chatReactionsSupported = true

/// The row's reactions (client_core `ChatRow.reactions`), empty when the message has none.
func messageReactions(_ row: ChatRow) -> [MessageReaction] {
    row.reactions.map { reaction in
        MessageReaction(emoji: reaction.emoji, count: Int(reaction.count), mine: reaction.mine,
                        reactors: reaction.reactors.map { MessageReactor(kind: $0.kind, companion_id: $0.companion_id, name: $0.name) })
    }
}

/// The quick set offered in the picker (R8).
let reactionEmojis = ["👍", "❤️", "😂", "🎉", "👀", "✅", "🙏", "🔥"]

/// What tapping a chip does: yours is removed, anyone else's adds yours.
func reactionToggle(_ reaction: MessageReaction) -> (emoji: String, on: Bool) { (reaction.emoji, !reaction.mine) }

/// VoiceOver for a chip: "👍, 2 reactions, including yours, from Juniper".
func reactionAccessibilityLabel(_ reaction: MessageReaction, companionNames: [String: String] = [:]) -> String {
    var parts = [reaction.emoji, reaction.count == 1 ? "1 reaction" : "\(reaction.count) reactions"]
    if reaction.mine { parts.append("including yours") }
    let companions = reaction.reactors.filter { $0.kind == "companion" }
        .map { reactor in reactor.companion_id.flatMap { companionNames[$0] } ?? reactor.name ?? "a companion" }
    if !companions.isEmpty { parts.append("from " + companions.joined(separator: ", ")) }
    return parts.joined(separator: ", ")
}

extension TranscriptModel {
    /// `chat_react` for this chat's message: idempotent add or remove of the user's reaction.
    func react(messageID: String, emoji: String, on: Bool) {
        guard chatReactionsSupported, let host else { return }
        let event = Event.chat_react(EventChatReact(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
                                                    workspace_id: workspaceID, thread_id: threadID,
                                                    message_id: messageID, emoji: emoji, on: on))
        Task { try? await host.send(event) }
    }
}

/// The message id a reaction targets: the stored message's id, else the row's.
func reactionMessageID(_ row: ChatRow) -> String { row.message_id ?? row.id }

/// Reactions are offered on stored messages only, not the live turn's provisional (streaming or
/// pending) rows, whose ids the daemon doesn't know yet (same rule as web).
func reactionAvailable(_ row: ChatRow) -> Bool {
    chatReactionsSupported && row.kind == "message" && row.delivery == "committed"
}

/// Reaction chips under a message: emoji, count, yours highlighted, companion reactors by avatar.
struct ReactionChips: View {
    let row: ChatRow
    let model: TranscriptModel
    var alignment: HorizontalAlignment = .leading
    @Environment(\.companionLauncher) private var companionLauncher

    var body: some View {
        let reactions = messageReactions(row)
        if !reactions.isEmpty {
            let companions = companionLauncher?.model.companions ?? []
            let names = Dictionary(companions.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            HStack(spacing: 4) {
                ForEach(reactions) { reaction in
                    Button {
                        let toggle = reactionToggle(reaction)
                        model.react(messageID: reactionMessageID(row), emoji: toggle.emoji, on: toggle.on)
                    } label: {
                        HStack(spacing: 3) {
                            Text(reaction.emoji).font(.system(size: 13))
                            ForEach(Array(reaction.reactors.filter { $0.kind == "companion" }.prefix(3).enumerated()), id: \.offset) { _, reactor in
                                if let entry = companions.first(where: { $0.id == reactor.companion_id }) {
                                    CompanionAvatar(entry: entry, width: 14, badges: false, decorative: true).frame(width: 16, height: 16)
                                }
                            }
                            if reaction.count > 1 { Text("\(reaction.count)").font(VerdeTheme.ui(11)).monospacedDigit() }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(reaction.mine ? VerdeTheme.accent.opacity(0.18) : VerdeTheme.alternate, in: Capsule())
                        .overlay(Capsule().stroke(reaction.mine ? VerdeTheme.accent.opacity(0.6) : VerdeTheme.border))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(reactionAccessibilityLabel(reaction, companionNames: names))
                    .accessibilityHint(reaction.mine ? "Removes your reaction." : "Adds your reaction.")
                }
            }
            .frame(maxWidth: .infinity, alignment: alignment == .trailing ? .trailing : .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("message-reactions")
        }
    }
}

/// The long-press picker's reactions (in the message's context menu).
struct ReactionMenu: View {
    let row: ChatRow
    let model: TranscriptModel

    var body: some View {
        if reactionAvailable(row) {
            let mine = Set(messageReactions(row).filter(\.mine).map(\.emoji))
            Menu {
                ForEach(reactionEmojis, id: \.self) { emoji in
                    Button { model.react(messageID: reactionMessageID(row), emoji: emoji, on: !mine.contains(emoji)) } label: {
                        Text(mine.contains(emoji) ? "\(emoji)  Remove" : emoji)
                    }
                    .accessibilityLabel(mine.contains(emoji) ? "Remove \(emoji)" : "React \(emoji)")
                }
            } label: { Label("React", systemImage: "face.smiling") }
        }
    }
}

// MARK: - Compact live status (companion chat)

/// Set by the companion screens: the companion whose live status replaces the noisy tool rows.
struct CompanionLiveStatus: Equatable {
    var appearance: CompanionAppearance
    var name: String
}

private struct CompanionLiveStatusKey: EnvironmentKey { static let defaultValue: CompanionLiveStatus? = nil }

extension EnvironmentValues {
    var companionLiveStatus: CompanionLiveStatus? {
        get { self[CompanionLiveStatusKey.self] }
        set { self[CompanionLiveStatusKey.self] = newValue }
    }
}

/// The tool items of the running turn (after the last user message): folded into the live status
/// row while the turn runs; a finished turn keeps its tool group as before.
func liveToolItemIDs(_ items: [TranscriptItem], turnActive: Bool) -> Set<String> {
    guard turnActive else { return [] }
    var out = Set<String>()
    for item in items.reversed() {
        switch item {
        case .message(let row) where row.role == "user": return out
        // A routine run or resolved-decision wake starts its turn just like a user message does.
        case .routine, .decisionResolved, .crewExchange, .delegation: return out
        case .tool, .toolGroup: out.insert(item.id)
        default: break
        }
    }
    return out
}

/// The status label and avatar state: needs you, working (a tool is running) or thinking.
func companionLiveLabel(waiting: Bool, toolRunning: Bool) -> (label: String, state: CompanionAvatarState) {
    if waiting { return ("Needs you", .waiting) }
    return toolRunning ? ("Working…", .working) : ("Thinking…", .thinking)
}

/// Whether any of `items` has a tool still running.
func transcriptToolRunning(_ items: [TranscriptItem]) -> Bool {
    items.contains { item in
        transcriptItemRows(item).contains { row in
            guard let status = row.tool?.status else { return false }
            return status == "running" || status == "pending" || status == "in_progress"
        }
    }
}
