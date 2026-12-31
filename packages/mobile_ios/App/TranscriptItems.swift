import Foundation

/// One visible transcript entry. Rows come from the core's thread projection; this layer only
/// groups and classifies them (desktop/web ChatPane parity, Android D-06) so each kind gets its
/// own renderer. Message bodies are never logged.
enum TranscriptItem: Identifiable {
    /// A user, assistant or plain system message rendered from the core's markdown AST.
    case message(ChatRow)
    /// A lone tool/command call.
    case tool(ChatRow)
    /// Consecutive tool calls (2+) or subagent calls (1+), collapsed behind a summary.
    case toolGroup([ChatRow], subagent: Bool)
    /// Model reasoning (`think` tool rows).
    case think(ChatRow)
    /// "Changed files" VERDE_DIFF_V2 summary row.
    case diff(ChatRow)
    /// System notices, including A-09 access-cap notices.
    case notice(ChatRow)
    /// Linked child chats' status notifications, delivered to their parent as a user or system
    /// turn; a batched delivery carries several (one card each).
    case childNotification(ChatRow, [ChildNotification])
    /// The latest provider usage summary, parsed by the core.
    case usage(ChatRow, ChatUsage)
    /// Live "Working · m:ss" footer for the core's active turn.
    case working(ChatTurn, waitingApproval: Bool)
    /// Pending tool approval.
    case approval(ChatApproval)
    /// U1: background commands (`kind == "background_task"`): one compact row, or a run of
    /// consecutive finished ones as one compact list. Running ones always stand alone.
    case background([ChatRow])
    /// A scheduled routine's run (the core's `routine` sender): one compact event row whose prompt
    /// expands on tap. Not a user message, so it takes no reactions and starts no user turn.
    case routine(ChatRow)
    /// A `[Verde decision resolved: ...]` continuation wake row (new `system` or legacy `user`):
    /// compact settled answered summary ("✓ title · Answered: choice labels"), never a user bubble.
    case decisionResolved(ChatRow, ResolvedDecisionPrompt)
    /// A companion's exchange with another chat, folded into one line (see CrewExchange.swift).
    case crewExchange(ChatRowCrewExchange, [ChatRow])
    /// The user left a decision to a companion (`system_event`): one quiet line of Verde's own, never
    /// the user's bubble and never the instruction the companion got. See DelegationEvent.swift.
    case delegation(ChatRow, ChatSystemEvent)

    var id: String {
        switch self {
        case .message(let row), .tool(let row), .think(let row), .diff(let row), .notice(let row), .usage(let row, _),
             .childNotification(let row, _), .routine(let row), .decisionResolved(let row, _), .delegation(let row, _):
            return "r:" + row.id
        case .toolGroup(let rows, let subagent): return toolGroupKey(rows.first?.id ?? "", subagent: subagent)
        case .working: return "working"
        case .approval(let approval): return "approval:\(approval.turn_id):\(approval.call_id)"
        case .background(let rows): return "b:" + (rows.first?.id ?? "")
        case .crewExchange(let exchange, _): return "crew:" + exchange.id
        }
    }

    /// Stable kind name (tests and accessibility identifiers).
    var kindName: String {
        switch self {
        case .message: return "Message"
        case .tool: return "Tool"
        case .toolGroup: return "ToolGroup"
        case .think: return "Think"
        case .diff: return "Diff"
        case .notice: return "Notice"
        case .childNotification: return "ChildNotification"
        case .usage: return "Usage"
        case .working: return "Working"
        case .approval: return "Approval"
        case .background: return "Background"
        case .routine: return "Routine"
        case .decisionResolved: return "DecisionResolved"
        case .crewExchange: return "CrewExchange"
        case .delegation: return "Delegation"
        }
    }
}

extension TranscriptItem {
    /// The same row with the same content. The parts parsed out of a row follow from its text. Cards
    /// about the running turn never count as the same: there is one of each at most.
    func drawsLike(_ other: TranscriptItem) -> Bool {
        switch (self, other) {
        case (.message(let a), .message(let b)), (.tool(let a), .tool(let b)), (.think(let a), .think(let b)), (.diff(let a), .diff(let b)),
             (.notice(let a), .notice(let b)), (.childNotification(let a, _), .childNotification(let b, _)),
             (.routine(let a), .routine(let b)), (.decisionResolved(let a, _), .decisionResolved(let b, _)),
             (.delegation(let a, _), .delegation(let b, _)):
            return a == b
        case (.toolGroup(let a, let x), .toolGroup(let b, let y)): return x == y && a == b
        case (.background(let a), .background(let b)): return a == b
        case (.crewExchange(let x, let a), .crewExchange(let y, let b)): return x == y && a == b
        default: return false
        }
    }
}

let diffMarker = "VERDE_DIFF_V2\n"
private let hiddenAuthor = "__verde_codex_background_snapshot"

func activeTurn(_ status: String) -> Bool {
    ["working", "waiting", "accepted", "running", "waiting_approval"].contains(status)
}

private func shellLike(_ body: String) -> Bool {
    let t = body.drop { $0.isWhitespace }
    if t.trimmingCharacters(in: .whitespacesAndNewlines).count < 8 { return false }
    return ["/usr/bin/bash", "/bin/bash", "bash -lc", "/usr/bin/env bash", "/bin/sh -lc", "/usr/bin/sh"].contains { t.hasPrefix($0) }
}

func isDiffRow(_ row: ChatRow) -> Bool {
    row.role == "system" && row.author == "Changed files" && row.body.hasPrefix(diffMarker)
}

func isThinkRow(_ row: ChatRow) -> Bool {
    row.role == "system" && (row.tool?.kind == "think" ||
        (row.tool == nil && row.kind == "tool" && (row.author == "Think" || row.author == "Thinking")))
}

func isCommandRow(_ row: ChatRow) -> Bool {
    guard row.role == "system" else { return false }
    if row.tool?.kind == "subagent" || row.author == "Subagent" { return true }
    if let tool = row.tool, tool.kind != "think" { return true }
    return row.author == "Ran command" || row.author == "Command failed" || row.author == "Command denied" || shellLike(row.body)
}

private let subagentToolNames: Set<String> = [
    "task", "agent", "subagent", "taskexecute", "spawnagent", "spawn_agent", "invoke_subagent",
]

private func normalizedSubagentToolName(_ raw: String) -> String {
    let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if lower.hasPrefix("run ") {
        return String(lower.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return lower
}

func isSubagentRow(_ row: ChatRow) -> Bool {
    if row.tool?.kind == "subagent" || row.author == "Subagent" { return true }
    if row.author == "Ran command" || row.author == "Command failed" { return false }
    if let tool = toolField(row.body, "Tool"), subagentToolNames.contains(normalizedSubagentToolName(tool)) {
        return true
    }
    if toolField(row.body, "Input")?.contains("\"subagent_type\"") == true { return true }
    return toolField(row.body, "Output")?.contains("<task id=\"") == true
}

/// Stable ref for opening a subagent view from a transcript row (`subagent:` query).
func subagentRef(_ row: ChatRow) -> String {
    if let id = row.tool?.id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return id }
    return row.id
}

/// Stable ref for opening a subagent view from an Agents panel entry (`subagent:` query).
func subagentRef(_ agent: ChatSubagent) -> String {
    if let id = agent.tool_call_id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return id }
    return agent.row_id
}

/// Human-readable title for a subagent card in the transcript.
func subagentDisplayTitle(_ row: ChatRow) -> String {
    if let summary = row.tool?.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
        return summary
    }
    if let title = row.tool?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
       !subagentToolNames.contains(normalizedSubagentToolName(title)) {
        return title
    }
    return "Subagent"
}

/// The `Label:\n...` section of a tool body, up to the next blank line.
func toolField(_ body: String, _ label: String) -> String? {
    let prefix = label + ":\n"
    let rest: Substring
    if body.hasPrefix(prefix) {
        rest = body.dropFirst(prefix.count)
    } else if let range = body.range(of: "\n\n" + prefix) {
        rest = body[range.upperBound...]
    } else {
        return nil
    }
    let value = rest.range(of: "\n\n").map { rest[..<$0.lowerBound] } ?? rest
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

func commandFailed(_ row: ChatRow) -> Bool {
    row.tool?.status == "failed" || row.author == "Command failed" || row.body.hasPrefix("Command failed")
}

/// Somebody said no when asked, so it didn't run.
func commandDenied(_ row: ChatRow) -> Bool { row.tool?.status == "denied" }

func commandRunning(_ row: ChatRow) -> Bool { row.tool?.status == "in_progress" || row.tool?.status == "pending" }

/// Whitespace-collapsed one-line preview of the leading slice of a (possibly huge) tool body.
func commandPreview(_ body: String, max: Int = 400) -> String {
    String(body.prefix(max)).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
}

/// First `max` lines without splitting a multi-megabyte body into lines.
func leadingLines(_ body: String, _ max: Int) -> (text: String, truncated: Bool) {
    let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, max > 0 else { return ("", false) }
    let scalars = text.unicodeScalars
    var from = scalars.startIndex
    for _ in 0..<max {
        guard let newline = scalars[from...].firstIndex(of: "\n") else { return (text, false) }
        from = scalars.index(after: newline)
    }
    let cut = scalars.index(before: from)
    return (String(scalars[..<cut]), from < scalars.endIndex)
}

func countLines(_ body: String) -> Int {
    let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? 0 : 1 + text.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
}

/// Host paths stay abstract on the phone; only the file name is shown.
func basename(_ path: String) -> String {
    var trimmed = Substring(path)
    while trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
    let name = trimmed.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
    return name.isEmpty ? path : name
}

struct ToolCounts: Equatable {
    var count: Int
    var completed: Int
    var failed: Int
    var running: Int
    var denied = 0
}

func toolCounts(_ rows: [ChatRow]) -> ToolCounts {
    var failed = 0, running = 0, denied = 0
    for row in rows {
        if commandFailed(row) { failed += 1 } else if commandRunning(row) { running += 1 } else if commandDenied(row) { denied += 1 }
    }
    return ToolCounts(count: rows.count, completed: rows.count - failed - running - denied, failed: failed, running: running, denied: denied)
}

/// "4 tool calls · 1 failed": the count, then only what didn't simply finish.
func toolGroupSummary(_ rows: [ChatRow], subagent: Bool, elapsed: String?) -> String {
    let c = toolCounts(rows)
    let noun = subagent ? (c.count == 1 ? "subagent" : "subagents") : (c.count == 1 ? "tool call" : "tool calls")
    var parts = ["\(c.count) \(noun)"]
    if c.failed > 0 { parts.append("\(c.failed) failed") }
    if c.denied > 0 { parts.append("\(c.denied) denied") }
    if c.running > 0 { parts.append("\(c.running) running") }
    if c.running > 0, let elapsed { parts.append(elapsed) }
    return parts.joined(separator: " · ")
}

func toolStatusLabel(_ row: ChatRow) -> String {
    if commandFailed(row) { return "Failed" }
    if commandRunning(row) { return "Running" }
    if commandDenied(row) { return "Denied" }
    return row.tool?.status == "cancelled" ? "Stopped" : "Completed"
}

/// What a tool row shows (desktop ToolRow parity): the core's parsed fields when it sends them,
/// else the row's author and body sections.
struct ToolParts: Equatable {
    var kind: String
    var title: String
    /// One plain line naming what the call acts on; empty when nothing fits.
    var summary: String
    var input: String?
    var output: String?
    var error: String?
}

/// The tool's kind (read, edit, delete, move, search, execute, think, fetch, mcp, subagent, other).
func toolKind(_ row: ChatRow) -> String {
    if let kind = row.tool?.kind, !kind.isEmpty { return kind }
    switch row.author.lowercased() {
    case "ran command", "command failed", "bash", "shell": return "execute"
    case "read": return "read"
    case "edit", "write", "multiedit": return "edit"
    case "search", "grep", "glob": return "search"
    case "subagent", "task": return "subagent"
    case "fetch", "webfetch", "websearch": return "fetch"
    default: return shellLike(row.body) ? "execute" : "other"
    }
}

/// SF Symbol per tool kind.
func toolSymbol(_ kind: String) -> String {
    switch kind {
    case "read": return "doc.text"
    case "edit": return "pencil"
    case "delete": return "trash"
    case "move": return "arrow.right"
    case "search": return "magnifyingglass"
    case "execute": return "terminal"
    case "think": return "lightbulb"
    case "fetch": return "globe"
    case "mcp": return "wrench.and.screwdriver"
    case "subagent": return "person.2"
    default: return "wrench"
    }
}

private let summaryKeys = ["command", "cmd", "file_path", "filePath", "path", "pattern", "query", "url", "name", "description"]

/// The value an input names first (command, path, pattern, url…), or its first plain line.
func toolInputSummary(_ input: String?) -> String {
    guard let input = input?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty else { return "" }
    if input.hasPrefix("{"), let data = input.data(using: .utf8),
       let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        for key in summaryKeys {
            if let value = object[key] as? String, !value.isEmpty { return oneLine(value) }
            if let parts = object[key] as? [String], !parts.isEmpty { return oneLine(parts.joined(separator: " ")) }
        }
        return ""
    }
    return oneLine(input)
}

private func oneLine(_ text: String) -> String {
    let first = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
    return String(first.prefix(300)).trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "`")))
}

func toolParts(_ row: ChatRow) -> ToolParts {
    let body = row.body
    let input = toolField(body, "Input")
    let output = toolField(body, "Output")
    let error = toolField(body, "Error")
    let sectioned = input != nil || output != nil || error != nil || toolField(body, "Tool") != nil
    let raw = body.trimmingCharacters(in: .whitespacesAndNewlines)
    let title = row.author.isEmpty ? "Tool" : row.author
    var summary = toolInputSummary(input)
    if summary.isEmpty, !sectioned { summary = oneLine(raw) }
    return coreToolParts(row, ToolParts(kind: toolKind(row), title: title, summary: summary, input: input,
                                        output: sectioned ? output : (raw.isEmpty ? nil : raw), error: error))
}

/// The core's parsed tool fields, where present, over the local fallback.
private func coreToolParts(_ row: ChatRow, _ fallback: ToolParts) -> ToolParts {
    guard let tool = row.tool else { return fallback }
    func present(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
    var parts = fallback
    if let title = present(tool.title) { parts.title = title }
    if let summary = present(tool.summary) { parts.summary = summary }
    // Sections come together from one parse; mixing the core's with the fallback's could repeat one.
    if present(tool.input) != nil || present(tool.output) != nil || present(tool.error) != nil {
        parts.input = present(tool.input)
        parts.output = present(tool.output)
        parts.error = present(tool.error)
    }
    return parts
}

/// The text Copy puts on the pasteboard: the whole tool body.
func toolCopyText(_ row: ChatRow) -> String { row.body }

/// A Read's output is the file's text: highlight it by the path's extension (S13).
func toolOutputLanguage(_ parts: ToolParts) -> String? {
    guard parts.kind == "read" else { return nil }
    let ext = (parts.summary as NSString).pathExtension.lowercased()
    return ext.isEmpty || ext.count > 10 ? nil : ext
}

/// One diff line's role in an Edit's unified-diff output.
enum ToolDiffLine: Equatable { case hunk, add, delete, context }

/// Unified-diff output (an Edit's result) is coloured like the patch view.
func toolOutputIsDiff(_ parts: ToolParts) -> Bool {
    guard parts.kind == "edit", let output = parts.output else { return false }
    return output.hasPrefix("@@") || output.contains("\n@@") || output.hasPrefix("--- ") || output.hasPrefix("diff --git")
}

func toolDiffLine(_ line: Substring) -> ToolDiffLine {
    if line.hasPrefix("@@") { return .hunk }
    if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") { return .hunk }
    if line.hasPrefix("+") { return .add }
    if line.hasPrefix("-") { return .delete }
    return .context
}

/// Consecutive live-voice lines from one speaker become one row (the first row's id, the last
/// row's delivery): a user turn's pieces are merged by `mergedSpeech` (which also cleans up older
/// saves of fragments and cumulative snapshots), a companion's replies become paragraphs.
func groupVoiceRows(_ rows: [ChatRow]) -> [ChatRow] {
    var out: [ChatRow] = []
    out.reserveCapacity(rows.count)
    var run: [ChatRow] = []
    func flush() {
        guard var merged = run.first else { return }
        if run.count > 1 {
            let bodies = run.map(\.body)
            merged.body = merged.role == "user" ? mergedSpeech(bodies)
                : bodies.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            merged.delivery = run[run.count - 1].delivery
        }
        out.append(merged)
        run = []
    }
    for row in rows {
        let voice = (row.role == "user" || row.role == "assistant") && isVoiceSpeaker(row.author)
        if let first = run.first, !(voice && row.role == first.role && row.author == first.author) { flush() }
        if voice { run.append(row) } else { out.append(row) }
    }
    flush()
    return out
}

/// A background command row (U1, core C10).
func isBackgroundRow(_ row: ChatRow) -> Bool { row.kind == "background_task" }

/// "Running", "Finished", "Failed", "Stopped": the same words as desktop and Android.
func backgroundStatusText(_ status: String?) -> String {
    switch status ?? "" {
    case "running": return "Running"
    case "completed": return "Finished"
    case "failed": return "Failed"
    case "stopped": return "Stopped"
    default: return (status ?? "").capitalized
    }
}

/// A finished task's line in a compact list: "pytest -q finished · 1 h ago".
func backgroundListLine(_ row: ChatRow, now: Int64) -> String {
    let label = backgroundLabel(row)
    let verb = backgroundStatusText(row.background?.status).lowercased()
    let when = (row.background?.finished_at_ms ?? row.background?.started_at_ms ?? row.created_at_ms).map { " · " + agoLabel($0, now) } ?? ""
    return "\(label) \(verb)\(when)"
}

/// The task's short name: the core's label, else the command's first line.
func backgroundLabel(_ row: ChatRow) -> String {
    let label = row.background?.label.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !label.isEmpty { return label }
    return row.body.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? "Background task"
}

/// The bar above the composer: "1 background task running", "2 background tasks running".
func backgroundBarText(_ count: Int) -> String {
    count == 1 ? "1 background task running" : "\(count) background tasks running"
}

/// Pure projection from the core's thread view to renderable items (oldest first).
func transcriptItems(_ view: ChatThreadView) -> [TranscriptItem] {
    if view.rows.contains(where: { $0.crew_exchange != nil }) { return foldCrewExchanges(view) }
    var out: [TranscriptItem] = []
    out.reserveCapacity(view.rows.count + 2)
    var run: [ChatRow] = []
    var runSubagent = false
    var finished: [ChatRow] = []
    func flushFinished() {
        if !finished.isEmpty { out.append(.background(finished)) }
        finished = []
    }
    func flushTools() {
        if run.isEmpty { return }
        if runSubagent { out.append(.toolGroup(run, subagent: true)) }
        else if run.count >= 2 { out.append(.toolGroup(run, subagent: false)) }
        else { out.append(.tool(run[0])) }
        run = []
        runSubagent = false
    }
    // At most one of the two runs is open at a time.
    func flush() { flushTools(); flushFinished() }
    let rows = view.rows.contains(where: { isVoiceSpeaker($0.author) }) ? groupVoiceRows(view.rows) : view.rows
    let lastUsage = view.usage == nil ? -1 : (rows.lastIndex { $0.role == "system" && $0.author == "Usage" } ?? -1)
    for (index, row) in rows.enumerated() {
        if row.author == hiddenAuthor { continue }
        // Before every check of the text or the ID: the core says what this row is.
        if let event = delegationEvent(row) {
            flush()
            out.append(.delegation(row, event))
            continue
        }
        if isSyntheticQuestionPrompt(row) {
            flush()
            continue
        }
        if isBackgroundRow(row) {
            // Tool runs end here; finished tasks gather into one list, a running one stands alone.
            flushTools()
            if row.background?.status == "running" {
                flushFinished()
                out.append(.background([row]))
            } else {
                finished.append(row)
            }
            continue
        }
        // Provenance from the core, checked before any body-based classification.
        if isRoutineRow(row) {
            flush()
            out.append(.routine(row))
            continue
        }
        if let notifications = childNotifications(role: row.role, body: row.body) {
            flush()
            out.append(.childNotification(row, notifications))
            continue
        }
        if let resolved = parseDecisionResolvedPrompt(role: row.role, body: row.body) {
            flush()
            out.append(.decisionResolved(row, resolved))
            continue
        }
        if row.role == "assistant" {
            let streaming = row.delivery == "streaming"
            let cleaned = stripAssistantQuietMarker(row.body, streaming: streaming)
            if cleaned.isEmpty && !row.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                flush()
                continue
            }
            if cleaned != row.body {
                flush()
                var copy = row
                copy.body = cleaned
                out.append(.message(copy))
                continue
            }
        }
        if isCommandRow(row) && !isDiffRow(row) {
            flushFinished()
            let subagent = isSubagentRow(row)
            if !run.isEmpty && subagent != runSubagent { flush() }
            runSubagent = subagent
            run.append(row)
            continue
        }
        flush()
        if isDiffRow(row) { out.append(.diff(row)) }
        else if isThinkRow(row) { out.append(.think(row)) }
        else if index == lastUsage, let usage = view.usage { out.append(.usage(row, usage)) }
        // R6: steers are stored as system rows; they read as the steering agent's (or your) message.
        else if row.role == "system" && !isSteerRow(row) { out.append(.notice(row)) }
        else { out.append(.message(row)) }
    }
    flush()
    if let approval = view.approval { out.append(.approval(approval)) }
    if let turn = view.turn, activeTurn(turn.status) {
        out.append(.working(turn, waitingApproval: turn.status == "waiting_approval" || view.approval != nil))
    }
    return out
}

func workingLabel(_ turn: ChatTurn, waitingApproval: Bool, elapsed: String?) -> String {
    let verb = turn.stop_pending ? "Stopping" : waitingApproval ? "Waiting for approval" : "Working"
    return elapsed.map { "\(verb) · \($0)" } ?? verb
}

func deliveryLabel(_ delivery: String) -> String? {
    switch delivery {
    case "optimistic": return "Sending…"
    case "streaming": return "Streaming"
    case "failed": return "Not sent"
    default: return nil
    }
}

/// Streaming bodies re-render per delta; only a bounded tail is sent for markdown until commit.
func streamTail(_ row: ChatRow, max: Int = 16_000) -> String {
    let units = row.body.utf16
    guard row.delivery == "streaming", units.count > max else { return row.body }
    var start = units.index(units.endIndex, offsetBy: -max)
    let scalars = row.body.unicodeScalars
    // Round up to a scalar boundary, then prefer starting after the next newline.
    while start.samePosition(in: scalars) == nil { start = units.index(after: start) }
    let tail = scalars[start...]
    if let newline = tail.firstIndex(of: "\n") { return String(scalars[scalars.index(after: newline)...]) }
    return String(tail)
}

struct ResolvedDecisionPrompt: Equatable {
    let title: String
    let answers: [String]
}

private let decisionResolvedPrefix = "[Verde decision resolved: "
private let decisionResolvedFooter = "Continue the waiting work using this decision."
private let decisionResolvedIntros = [
    "The user answered this pending decision:",
    "The companion decided this delegated item:",
]

private func isDecisionIDToken(_ token: Substring) -> Bool {
    !token.isEmpty && !token.contains(where: { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == "[" || $0 == "]" })
}

private func stripDecisionHeaderID(_ inside: Substring) -> String {
    let trimmed = inside.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasSuffix(")"), let range = trimmed.range(of: " (", options: .backwards) {
        let token = trimmed[range.upperBound..<trimmed.index(before: trimmed.endIndex)]
        if isDecisionIDToken(token) {
            return String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    return trimmed
}

private func stripQuestionBulletPrefix(_ line: String) -> String {
    let rest = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    var searchStart = rest.startIndex
    while let openRange = rest.range(of: " (", range: searchStart..<rest.endIndex) {
        if let closeRange = rest.range(of: "): ", range: openRange.upperBound..<rest.endIndex) {
            let qid = rest[openRange.upperBound..<closeRange.lowerBound]
            if isDecisionIDToken(qid) {
                return String(rest[closeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        searchStart = openRange.upperBound
    }
    return rest.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func cleanDecisionChoiceText(_ raw: String) -> String {
    var out = ""
    out.reserveCapacity(raw.count)
    var i = raw.startIndex
    var atSegmentStart = true
    while i < raw.endIndex {
        if atSegmentStart && raw[i...].hasPrefix("Other: ") {
            i = raw.index(i, offsetBy: "Other: ".count)
            atSegmentStart = false
            continue
        }
        if raw[i] == " " {
            let next = raw.index(after: i)
            if next < raw.endIndex && raw[next] == "[" {
                let tokenStart = raw.index(after: next)
                if let close = raw[tokenStart...].firstIndex(of: "]") {
                    let token = raw[tokenStart..<close]
                    let after = raw.index(after: close)
                    let boundary = after == raw.endIndex || raw[after...].hasPrefix(", ")
                    if boundary && isDecisionIDToken(token) {
                        i = after
                        continue
                    }
                }
            }
        }
        let ch = raw[i]
        out.append(ch)
        if ch == " " && i > raw.startIndex && raw[raw.index(before: i)] == "," {
            atSegmentStart = true
        } else {
            atSegmentStart = false
        }
        i = raw.index(after: i)
    }
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Parses `[Verde decision resolved: <title> (<id>)]` continuation wakes (new `system` or legacy `user`).
func parseDecisionResolvedPrompt(role: String, body: String) -> ResolvedDecisionPrompt? {
    guard role == "user" || role == "system" else { return nil }
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix(decisionResolvedPrefix) else { return nil }
    let headerEnd = trimmed.firstIndex(of: "\n") ?? trimmed.endIndex
    let header = trimmed[..<headerEnd].trimmingCharacters(in: CharacterSet(charactersIn: "\r "))
    guard header.count > decisionResolvedPrefix.count, header.hasSuffix("]") else { return nil }
    let startIdx = header.index(header.startIndex, offsetBy: decisionResolvedPrefix.count)
    let endIdx = header.index(before: header.endIndex)
    let titleRaw = stripDecisionHeaderID(header[startIdx..<endIdx])
    let title = titleRaw.isEmpty ? "Decision" : titleRaw
    guard headerEnd < trimmed.endIndex else { return ResolvedDecisionPrompt(title: title, answers: []) }

    var rest = String(trimmed[trimmed.index(after: headerEnd)...]).trimmingCharacters(in: .whitespacesAndNewlines)
    for intro in decisionResolvedIntros where rest.hasPrefix(intro) {
        rest = String(rest.dropFirst(intro.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        break
    }
    if rest.hasSuffix(decisionResolvedFooter) {
        rest = String(rest.dropLast(decisionResolvedFooter.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard !rest.isEmpty else { return ResolvedDecisionPrompt(title: title, answers: []) }

    let lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    let answers: [String]
    if lines.contains(where: { $0.hasPrefix("- ") }) {
        answers = lines.filter { $0.hasPrefix("- ") }
            .map { cleanDecisionChoiceText(stripQuestionBulletPrefix($0)) }
            .filter { !$0.isEmpty }
    } else {
        let joined = lines.joined(separator: " ")
        answers = joined.isEmpty ? [] : [joined]
    }
    return ResolvedDecisionPrompt(title: title, answers: answers)
}

private let syntheticQuestionPrompts: Set<String> = [
    "[Verde] A crew question is ready for your review.",
    "[Verde] The user asked you to decide.",
]

/// Synthetic companion wake prompts for crew question review/delegation are internal control
/// messages and must never appear as human user bubbles.
func isSyntheticQuestionPrompt(_ row: ChatRow) -> Bool {
    let mid = row.message_id ?? row.id
    if mid.hasSuffix(":user") &&
        (mid.hasPrefix("turn:child-event:question:review:") || mid.hasPrefix("turn:child-event:question:delegate:")) {
        return true
    }
    guard row.role == "user" || row.role == "system" else { return false }
    return syntheticQuestionPrompts.contains(row.body.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// R6: a steer, fenced (from an agent) or stored under a `turn:<t>:steer:<id>` message id.
func isSteerRow(_ row: ChatRow) -> Bool {
    parentSteerBody(role: row.role, body: row.body) != nil || row.id.contains(":steer:") || (row.message_id ?? "").contains(":steer:")
}

/// A tool group's identity: its kind and first row.
func toolGroupKey(_ firstRowID: String, subagent: Bool) -> String { "g:\(subagent ? "subagent" : "tool"):" + firstRowID }
