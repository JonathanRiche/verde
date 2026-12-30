import SwiftUI

// A companion's exchange with another chat (a crew or another companion), folded into one line. The
// background service decides which rows belong to it (`ChatRow.crew_exchange`); this only groups the
// marked ones and never looks at wording.

/// `transcriptItems` for a page with marked rows: each exchange becomes one item where its first
/// loaded row is, and every other row stays where it was.
func foldCrewExchanges(_ view: ChatThreadView) -> [TranscriptItem] {
    var groups: [String: [ChatRow]] = [:]
    for row in view.rows {
        if let exchange = row.crew_exchange { groups[exchange.id, default: []].append(row) }
    }
    let lastUsage = view.usage == nil ? nil : view.rows.last { $0.role == "system" && $0.author == "Usage" }?.id
    var out: [TranscriptItem] = []
    var plain: [ChatRow] = []
    func flush() {
        if plain.isEmpty { return }
        var part = view
        part.rows = plain
        part.turn = nil
        part.approval = nil
        if lastUsage == nil || !plain.contains(where: { $0.id == lastUsage }) { part.usage = nil }
        out += transcriptItems(part)
        plain = []
    }
    var placed = Set<String>()
    for row in view.rows {
        guard let exchange = row.crew_exchange else { plain.append(row); continue }
        guard placed.insert(exchange.id).inserted else { continue }
        flush()
        out.append(.crewExchange(exchange, groups[exchange.id] ?? []))
    }
    flush()
    // The approval and the working footer stay at the end, outside every fold.
    var tail = view
    tail.rows = []
    tail.usage = nil
    return out + transcriptItems(tail)
}

/// The other chat's name; the service leaves it empty when it doesn't know it.
func crewExchangeName(_ exchange: ChatRowCrewExchange) -> String {
    let name = exchange.name.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? "another chat" : name
}

/// The companion's answer to the other chat, if one with text is loaded.
func crewExchangeReply(_ rows: [ChatRow]) -> ChatRow? {
    rows.last { row in
        row.role == "assistant" && !stripAssistantQuietMarker(row.body, streaming: row.delivery == "streaming")
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Who the line is from and to: the companion's answer, or only what the other chat sent.
func crewExchangeEnds(_ exchange: ChatRowCrewExchange, rows: [ChatRow], companion: String) -> (from: String, to: String) {
    let other = crewExchangeName(exchange)
    return crewExchangeReply(rows) != nil ? (companion, other) : (other, companion)
}

func crewExchangeTime(_ rows: [ChatRow]) -> Int64? {
    (crewExchangeReply(rows) ?? rows.first { $0.role == "user" } ?? rows.first)?.created_at_ms
}

/// The time today, else the date and time (as on Android).
func crewExchangeTimeLabel(_ ms: Int64?, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String? {
    guard let ms else { return nil }
    let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    let format = DateFormatter()
    format.calendar = calendar
    format.timeZone = calendar.timeZone
    format.locale = locale
    format.timeStyle = .short
    format.dateStyle = calendar.isDate(date, inSameDayAs: now) ? .none : .medium
    return format.string(from: date)
}

/// The opened exchange, in order. Every message names its author, also in the companion's compact chat.
func crewExchangeItems(_ exchange: ChatRowCrewExchange, rows: [ChatRow], companion: ChatSender?) -> [TranscriptItem] {
    let shown = rows.map { row -> ChatRow in
        var plain = row
        plain.crew_exchange = nil
        if row.role == "assistant", row.sender == nil { plain.sender = companion }
        // The service proved an agent sent it, so it never reads as "You". It names the chat in the
        // exchange and not in the author, which may be older or only what the sender claimed.
        if row.role == "user" {
            let who = rowAttribution(role: row.role, body: row.body, rowID: row.id, messageID: row.message_id, senderKind: row.sender?.kind,
                                     senderID: row.sender?.companion_id, senderName: row.sender?.name, companions: [], author: row.author)
            if who.speaker == .you || who.speaker == .agent {
                let name = exchange.name.trimmingCharacters(in: .whitespacesAndNewlines)
                plain.author = name.isEmpty ? "Agent" : "Agent \u{00b7} " + name
            }
        }
        return plain
    }
    // A page around the opened rows; only its rows matter to `transcriptItems`.
    return transcriptItems(ChatThreadView(
        thread: ThreadSummary(workspace_id: "", thread_id: "", title: "", provider: "", model: nil, cwd: nil, open: true, archived: false,
                              last_activity_at_ms: nil, status: "idle", history_bucket: ""),
        rows: shown, page: ChatPage(has_older: false, cursor: nil, loading: false), turn: nil, approval: nil, usage: nil, stale: false, error: nil))
}

private struct InCrewExchangeKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Set inside an opened exchange: its crew result cards start open, so one tap shows the full text.
    var inCrewExchange: Bool {
        get { self[InCrewExchangeKey.self] }
        set { self[InCrewExchangeKey.self] = newValue }
    }
}

/// One line in the crew cards' look, "Juniper → Connections crew" and the time; a tap shows the whole exchange.
struct CrewExchangeRow: View {
    let exchange: ChatRowCrewExchange
    let rows: [ChatRow]
    let model: TranscriptModel
    let turnStartedAt: Int64?
    @Environment(\.companionSpeaker) private var speaker
    @Environment(\.transcriptFind) private var transcriptFind
    @Environment(\.companionLauncher) private var companionLauncher

    var body: some View {
        let entry = companionLauncher?.model.companions.first { $0.thread_id == model.threadID }
        let companion = [speaker, entry?.name].compactMap { $0 }.first { !$0.isEmpty }
        let ends = crewExchangeEnds(exchange, rows: rows, companion: companion ?? "Companion")
        let time = crewExchangeTimeLabel(crewExchangeTime(rows))
        // Keyed by the turn: it stays open while the turn finishes and when older rows of it load.
        let key = "crew:" + exchange.id
        let expanded = model.disclosure.flag(key) || rows.contains(where: { $0.id == transcriptFind?.active_message_id })
        VStack(alignment: .leading, spacing: 0) {
            Button { model.disclosure.toggle(key) } label: {
                HStack(spacing: 8) {
                    Text(ends.from + " → " + ends.to).font(VerdeTheme.ui(14, bold: true)).foregroundStyle(VerdeTheme.muted)
                        .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                    if let time { Text(time).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle).lineLimit(1).fixedSize() }
                    DisclosureChevron(expanded: expanded)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([ends.from + " to " + ends.to, time].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Collapse" : "Expand")
            .accessibilityIdentifier("crew-exchange")
            if expanded {
                let sender = companion.map { ChatSender(kind: "companion", companion_id: entry?.id ?? "", name: $0) }
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(crewExchangeItems(exchange, rows: rows, companion: sender)) { item in
                        TranscriptRow(item: item, model: model, turnStartedAt: turnStartedAt)
                    }
                }
                .padding([.horizontal, .bottom], 8)
                .environment(\.inCrewExchange, true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
