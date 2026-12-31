import SwiftUI
import UIKit

enum ChatFindDirection: String {
    case older, newer

    static func enter(shift: Bool) -> Self { shift ? .newer : .older }
}

private struct ChatFindCoveredKey: EnvironmentKey { static let defaultValue = false }
private struct ChatFindProjectionKey: EnvironmentKey { static let defaultValue: ChatFind? = nil }
private struct ChatFindHighlightKey: EnvironmentKey { static let defaultValue: ChatFindHighlight? = nil }

extension EnvironmentValues {
    var chatFindCovered: Bool {
        get { self[ChatFindCoveredKey.self] }
        set { self[ChatFindCoveredKey.self] = newValue }
    }
    var transcriptFind: ChatFind? {
        get { self[ChatFindProjectionKey.self] }
        set { self[ChatFindProjectionKey.self] = newValue }
    }
    var chatFindHighlight: ChatFindHighlight? {
        get { self[ChatFindHighlightKey.self] }
        set { self[ChatFindHighlightKey.self] = newValue }
    }
}

struct ChatFindButton: View {
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Image(systemName: "magnifyingglass")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Find in chat")
        .keyboardShortcut("f", modifiers: .command)
    }
}

struct ChatFindBar: View {
    let find: ChatFind
    let focusRequest: Int
    let update: (String, Bool, Bool) -> Void
    let step: (ChatFindDirection) -> Void
    let close: () -> Void
    @FocusState private var focused: Bool
    @State private var query: String
    @State private var matchCase: Bool
    @State private var tools: Bool

    init(find: ChatFind, focusRequest: Int, update: @escaping (String, Bool, Bool) -> Void,
         step: @escaping (ChatFindDirection) -> Void, close: @escaping () -> Void) {
        self.find = find
        self.focusRequest = focusRequest
        self.update = update
        self.step = step
        self.close = close
        _query = State(initialValue: find.query)
        _matchCase = State(initialValue: find.case_sensitive)
        _tools = State(initialValue: find.include_tools)
    }

    private var count: String {
        if find.loading && find.total_occurrences == 0 { return "…" }
        return "\(find.active_occurrence_index) / \(find.total_occurrences)\(find.capped ? "+" : "")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                TextField("Find…", text: Binding(get: { query }, set: { next in
                    guard next.utf8.count <= 256, !next.contains(where: \.isNewline) else { return }
                    query = next
                    update(query, matchCase, tools)
                }))
                .font(VerdeTheme.ui(14))
                .accessibilityLabel("Search in chat")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
                .submitLabel(.search)
                .onSubmit { step(.older) }
                .onKeyPress(keys: [.return], phases: .down) { key in
                    step(.enter(shift: key.modifiers.contains(.shift)))
                    return .handled
                }
                .padding(.horizontal, 8)
                .frame(minHeight: 44)
                Text(count).font(VerdeTheme.ui(12)).monospacedDigit().lineLimit(1)
                Menu {
                    Toggle("Match case", isOn: Binding(get: { matchCase }, set: {
                        matchCase = $0
                        update(query, matchCase, tools)
                    }))
                    Toggle("Include tool details", isOn: Binding(get: { tools }, set: {
                        tools = $0
                        update(query, matchCase, tools)
                    }))
                } label: {
                    Text("Aa").foregroundStyle(matchCase || tools ? VerdeTheme.accent : VerdeTheme.muted)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Search options")
                control("arrow.up", "Older match") { step(.older) }.disabled(find.total_occurrences == 0)
                control("arrow.down", "Newer match") { step(.newer) }.disabled(find.total_occurrences == 0)
                control("xmark", "Close search") { focused = false; close() }
                    .keyboardShortcut(.cancelAction)
            }
            if find.loaded_only && !find.query.isEmpty && !find.loading {
                Text("Searching loaded messages only").font(VerdeTheme.ui(11))
                    .foregroundStyle(VerdeTheme.muted).padding(.horizontal, 8).padding(.bottom, 4)
            }
        }
        .padding(.horizontal, 4)
        .background(VerdeTheme.panel)
        .onChange(of: focusRequest, initial: true) { _, _ in focused = true }
        .onChange(of: find.loading ? nil : find.total_occurrences) { _, total in
            if let total, !query.isEmpty, UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .announcement, argument: "\(total) matches")
            }
        }
        .onDisappear { focused = false }
    }

    private func control(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Mirror the daemon's ASCII-only folding and non-overlapping substring matching.
func chatFindRanges(_ text: String, query: String, caseSensitive: Bool, limit: Int = 64) -> [NSRange] {
    guard !query.isEmpty, limit > 0 else { return [] }
    func asciiFold(_ string: String) -> String {
        String(decoding: string.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
    }
    let source = (caseSensitive ? text : asciiFold(text)) as NSString
    let needle = caseSensitive ? query : asciiFold(query)
    var start = 0
    var ranges: [NSRange] = []
    while ranges.count < limit && start < source.length {
        let range = source.range(of: needle, options: .literal, range: NSRange(location: start, length: source.length - start))
        guard range.location != NSNotFound else { break }
        ranges.append(range)
        start = NSMaxRange(range)
    }
    return ranges
}

struct ChatFindHighlight: Equatable {
    let query: String
    let caseSensitive: Bool
    let activeMatch: Int
    var preceding = 0
    var scanLimit: Int { max(64, activeMatch) }

    func after(_ text: String) -> Self {
        var next = self
        next.preceding += chatFindRanges(text, query: query, caseSensitive: caseSensitive, limit: scanLimit - preceding).count
        return next
    }

    func apply(_ original: AttributedString) -> AttributedString {
        var result = original
        let text = String(original.characters)
        let passiveLimit = activeMatch > 64 ? 63 : 64
        for (index, hit) in chatFindRanges(text, query: query, caseSensitive: caseSensitive, limit: scanLimit - preceding).enumerated() {
            let occurrence = preceding + index + 1
            guard occurrence <= passiveLimit || occurrence == activeMatch,
                  let range = Range(hit, in: text),
                  let start = AttributedString.Index(range.lowerBound, within: result),
                  let end = AttributedString.Index(range.upperBound, within: result) else { continue }
            let amber = Color(red: 1, green: 0.76, blue: 0.36)
            if occurrence == activeMatch {
                result[start..<end][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = amber
                result[start..<end][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color(red: 0.14, green: 0.09, blue: 0.03)
            } else {
                result[start..<end][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = amber.opacity(0.27)
            }
        }
        return result
    }
}

extension ChatFind {
    func highlight(_ id: String) -> ChatFindHighlight? {
        guard !query.isEmpty, matches.contains(where: { $0.message_id == id }) else { return nil }
        return ChatFindHighlight(query: query, caseSensitive: case_sensitive, activeMatch: active_message_id == id ? Int(active_match_in_message) : 0)
    }
}

func chatFindItemID(_ messageID: String?, in items: [TranscriptItem]) -> String? {
    guard let messageID else { return nil }
    for item in items {
        switch item {
        case .message(let row), .tool(let row), .think(let row), .diff(let row), .notice(let row),
             .usage(let row, _), .childNotification(let row, _), .routine(let row), .decisionResolved(let row, _):
            if row.id == messageID { return item.id }
        case .toolGroup(let rows, _), .crewExchange(_, let rows), .background(let rows):
            if rows.contains(where: { $0.id == messageID }) { return item.id }
        // A delegation line is left out of search, like the instruction it stands for.
        case .working, .approval, .delegation:
            break
        }
    }
    return nil
}

/// Provider subagents are a read-only projection of their parent chat's loaded rows.
struct LocalChatFind {
    private(set) var active = false
    private var query = ""
    private var matchCase = false
    private var tools = false
    private var selection: (id: String, occurrence: UInt32)?

    mutating func open() { active = true }
    mutating func close() { self = Self() }
    mutating func update(_ text: String, _ caseSensitive: Bool, _ includeTools: Bool) {
        query = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        matchCase = caseSensitive
        tools = includeTools
        selection = nil
    }

    mutating func step(_ direction: ChatFindDirection, rows: [ChatRow]) {
        guard let view = view(rows), view.total_occurrences > 0 else { return }
        let total = view.total_occurrences
        let index = view.active_occurrence_index
        var next = direction == .older ? (index <= 1 ? total : index - 1) : (index == total ? 1 : index + 1)
        for hit in view.matches {
            if next <= hit.match_count { selection = (hit.message_id, next); return }
            next -= hit.match_count
        }
    }

    func view(_ rows: [ChatRow]) -> ChatFind? {
        guard active else { return nil }
        let hits: [ChatFindMatch] = rows.compactMap { row in
            guard let body = chatFindBody(row, tools: tools) else { return nil }
            let count = chatFindRanges(body, query: query, caseSensitive: matchCase, limit: 256).count
            return count == 0 ? nil : ChatFindMatch(message_id: row.id, match_count: UInt32(count))
        }
        let index = hits.firstIndex(where: { $0.message_id == selection?.id }) ?? hits.indices.last
        let hit = index.map { hits[$0] }
        let occurrence = hit.map { match in min(match.match_count, match.message_id == selection?.id ? selection?.occurrence ?? match.match_count : match.match_count) } ?? 0
        let preceding = index.map { position in hits.prefix(position).reduce(UInt32(0)) { $0 + $1.match_count } } ?? 0
        return ChatFind(active: true, query: query, case_sensitive: matchCase, include_tools: tools, loading: false,
                        loaded_only: true, capped: false, total_occurrences: hits.reduce(0) { $0 + $1.match_count },
                        active_occurrence_index: preceding + occurrence, active_message_id: hit?.message_id,
                        active_match_in_message: occurrence, matches: hits)
    }
}

private func chatFindBody(_ row: ChatRow, tools: Bool) -> String? {
    guard !row.author.hasPrefix("__verde_"), row.system_event == nil else { return nil }
    if row.role == "assistant" && isSuppressedQuietAssistant(row.body, streaming: row.delivery == "streaming") { return nil }
    if row.role == "system" && ["Background command", "Backgrounded command", "Background task completed",
                                "Background task failed", "Background task stopped"].contains(row.author) { return nil }
    if row.id.hasSuffix(":user") && (row.id.hasPrefix("turn:child-event:question:review:") ||
                                    row.id.hasPrefix("turn:child-event:question:delegate:")) { return nil }
    guard row.role == "assistant" || row.role == "user" || (tools && row.role == "system") else { return nil }
    if row.role != "assistant" && ["[Verde] A crew question is ready for your review.", "[Verde] The user asked you to decide."].contains(
        row.body.trimmingCharacters(in: .whitespacesAndNewlines)) { return nil }
    let rawBody = row.role == "assistant" ? stripTrailingQuietMarkers(row.body) : row.body
    let markerV2 = "VERDE_DIFF_V2\n"
    if rawBody.hasPrefix(markerV2) {
        return extractDiffV2Text(String(rawBody.dropFirst(markerV2.count)))
    }
    let markerV1 = "EDITORTS_DIFF_V1\n"
    if rawBody.hasPrefix(markerV1) {
        return extractDiffV1Text(String(rawBody.dropFirst(markerV1.count)))
    }
    let whitespace = CharacterSet.whitespacesAndNewlines
    let decision = rawBody.trimmingCharacters(in: whitespace)
    if decision.hasPrefix("[Verde decision resolved: ") {
        guard let end = decision.firstIndex(of: "\n") else { return "" }
        var rest = decision[decision.index(after: end)...].trimmingCharacters(in: whitespace)
        for intro in ["The user answered this pending decision:", "The companion decided this delegated item:"] where rest.hasPrefix(intro) {
            rest = String(rest.dropFirst(intro.count))
            break
        }
        let footer = "Continue the waiting work using this decision."
        if rest.hasSuffix(footer) { rest = String(rest.dropLast(footer.count)) }
        return rest.trimmingCharacters(in: whitespace)
    }
    if let end = rawBody.range(of: "\nTranscript:\n") { return String(rawBody[..<end.lowerBound]) }
    return rawBody
}

private let chatFindTrailingQuietMarkers: Set<String> = ["<no_reply/>", "<no_reply />", "[no_reply]", "<silent/>", "<silent />"]

private func stripTrailingQuietMarkers(_ body: String) -> String {
    let bytes = Array(body.utf8)
    var end = bytes.count
    while end > 0 {
        while end > 0 && (bytes[end - 1] == 0x0A || bytes[end - 1] == 0x0D || bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09) {
            end -= 1
        }
        guard end > 0 else { return "" }
        let lineStart = bytes[..<end].lastIndex(where: { $0 == 0x0A || $0 == 0x0D }).map { $0 + 1 } ?? 0
        let line = String(decoding: bytes[lineStart..<end], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if chatFindTrailingQuietMarkers.contains(line) {
            end = lineStart
            continue
        }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }
    return ""
}

private func extractDiffV2Text(_ rest: String) -> String {
    let bytes = Array(rest.utf8)
    var parts: [String] = []
    var offset = 0
    while offset < bytes.count {
        guard let nl = bytes[offset...].firstIndex(of: 0x0A) else { break }
        let header = String(decoding: bytes[offset..<nl], as: UTF8.self)
        offset = nl + 1
        guard header.hasPrefix("FILE\t") else { break }
        let cols = header.dropFirst(5).split(separator: "\t", omittingEmptySubsequences: false)
        guard cols.count == 4,
              let pathLen = Int(cols[0]), pathLen >= 0,
              let patchLen = Int(cols[3]), patchLen >= 0,
              pathLen <= bytes.count - offset,
              patchLen <= bytes.count - offset - pathLen else { break }
        parts.append(String(decoding: bytes[offset..<(offset + pathLen)], as: UTF8.self))
        offset += pathLen
        if patchLen > 0 {
            parts.append(String(decoding: bytes[offset..<(offset + patchLen)], as: UTF8.self))
            offset += patchLen
        }
    }
    return parts.joined(separator: "\n")
}

private func extractDiffV1Text(_ rest: String) -> String {
    let bytes = Array(rest.utf8)
    var parts: [String] = []
    var offset = 0
    while offset < bytes.count {
        guard let nl = bytes[offset...].firstIndex(of: 0x0A) else { break }
        let header = String(decoding: bytes[offset..<nl], as: UTF8.self)
        offset = nl + 1
        guard header.hasPrefix("FILE\t") else { continue }
        let cols = header.dropFirst(5).split(separator: "\t", omittingEmptySubsequences: false)
        guard cols.count >= 4,
              let patchLen = Int(cols[3]), patchLen >= 0,
              patchLen <= bytes.count - offset else { break }
        parts.append(String(cols[0]))
        if patchLen > 0 {
            parts.append(String(decoding: bytes[offset..<(offset + patchLen)], as: UTF8.self))
            offset += patchLen
        }
        if offset < bytes.count && bytes[offset] == 0x0A { offset += 1 }
    }
    return parts.joined(separator: "\n")
}
