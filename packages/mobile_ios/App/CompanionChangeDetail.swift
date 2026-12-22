import SwiftUI
import UIKit

/*
 * R10: what exactly a self-change chip changed. Tapping "✏️ Updated personality", "Remembered …",
 * "Forgot …", a profile/autonomy/scope chip or a "📌 Rule …" chip opens a sheet (the transcript
 * keeps its scroll position) with the event's own record: added lines in green with "+", removed
 * lines in red with "−", a replacement as a −/+ pair, fields as before/after pairs.
 *
 * The record comes from client_core: event `companion_change_load {companion_id, change_id? |
 * tool_call_id?, workspace_id?, thread_id?}` and selector `companion_change:<key>` (generated
 * `CompanionChangeView`), key = `change_id`, else `tool:<tool_call_id>`. Legacy calls (no row
 * before R10) and older hosts (`method_not_found` …, which the core reports as `legacy`) show the
 * honest legacy text plus the call's own input as "Requested change", never a reconstructed diff.
 * Change text is user content and is never logged.
 */

/// client_core handles `companion_change_load` and publishes `companion_change:<key>`.
let companionChangeDetailSupported = true

/// The contract's text for changes made before Verde kept change history.
let companionChangeLegacyText = "Details weren't recorded for this change (it happened before Verde kept change history)."

/// Which event a chip stands for: its tool call, and the `change_id` its result carries (R10 hosts).
struct CompanionChangeRef: Equatable {
    /// What changed, without the chip's emoji ("Updated personality").
    var title: String
    var toolCallID = ""
    var changeID = ""
    var createdAtMs: Int64?
    /// The call's own input, shown on legacy events as "Requested change".
    var requested: String?

    /// client_core's cache key: the change id, else `tool:<tool_call_id>`.
    var key: String {
        if !changeID.isEmpty { return changeID }
        return toolCallID.isEmpty ? "" : "tool:" + toolCallID
    }
    var selector: String { "companion_change:" + key }

    /// The same event under another title (a rule chip names its scope only when it renders).
    func titled(_ title: String) -> CompanionChangeRef {
        var copy = self
        copy.title = title
        return copy
    }
}

/// Where the chips' records are loaded from (the companion's own thread).
struct CompanionChangeContext {
    let model: CompanionModel
    let companionID: String
    let workspaceID: String
    let threadID: String
}

// MARK: - Lines and states (pure)

/// One rendered line of a change.
struct CompanionChangeLine: Equatable {
    enum Kind: Equatable { case add, remove, context }
    var kind: Kind
    var text: String

    /// "+ ", "− " (U+2212) or two spaces.
    var prefix: String {
        switch kind {
        case .add: return "+ "
        case .remove: return "\u{2212} "
        case .context: return "  "
        }
    }
}

/// The change's lines: hunks split into lines (keeping their kind; gap markers as "⋯"),
/// fields as −before/+after pairs.
func companionChangeLines(_ change: CompanionChange?) -> [CompanionChangeLine] {
    guard let change else { return [] }
    var out: [CompanionChangeLine] = []
    for hunk in change.hunks {
        // Skipped unchanged lines between change runs.
        if hunk.gap { out.append(CompanionChangeLine(kind: .context, text: "⋯")); continue }
        let kind: CompanionChangeLine.Kind
        switch hunk.kind {
        case "add": kind = .add
        case "remove": kind = .remove
        default: kind = .context
        }
        var parts = hunk.text.components(separatedBy: "\n")
        if parts.count > 1, parts.last == "" { parts.removeLast() }
        out += parts.map { CompanionChangeLine(kind: kind, text: $0) }
    }
    for field in change.fields {
        let label = field.name.replacingOccurrences(of: "_", with: " ")
        if let before = field.before { out.append(CompanionChangeLine(kind: .remove, text: label + ": " + before)) }
        if let after = field.after { out.append(CompanionChangeLine(kind: .add, text: label + ": " + after)) }
    }
    return out
}

/// The lines as plain text for the clipboard, prefixes included.
func companionChangeCopyText(_ lines: [CompanionChangeLine]) -> String {
    lines.map { $0.prefix + $0.text }.joined(separator: "\n")
}

/// What the sheet shows (the record itself is read from the view for `.ready`).
enum CompanionChangePhase: Equatable {
    case loading
    case ready
    /// `redacted` or `expired`.
    case unavailable(String)
    case legacy
    case error(String)
}

/// Codes meaning the host can't look changes up (an older daemon or core): shown as legacy, not an error.
let companionChangeUnsupportedCodes: Set<String> = ["unsupported", "method_not_found", "unknown_method", "forbidden", "scope_denied",
                                                     "rejected", "not_implemented"]

/// The sheet's phase from the core's `companion_change:<key>` view and the load receipt's failure code.
func companionChangePhase(supported: Bool, view: CompanionChangeView?, loadCode: String?) -> CompanionChangePhase {
    guard supported else { return .legacy }
    func failed(_ code: String) -> CompanionChangePhase {
        companionChangeUnsupportedCodes.contains(code) ? .legacy : .error(code)
    }
    guard let view else { return loadCode.map(failed) ?? .loading }
    switch view.state {
    case "ready":
        guard let change = view.change else { return .legacy }
        return change.unavailable.isEmpty ? .ready : .unavailable(change.unavailable)
    case "unavailable":
        // `not_found` for a known change id: past the daemon's retention.
        let reason = view.reason.isEmpty ? (view.change?.unavailable ?? "") : view.reason
        return .unavailable(reason == "redacted" ? "redacted" : "expired")
    case "legacy": return .legacy
    case "error": return failed(view.error?.code ?? loadCode ?? "failed")
    default: return loadCode.map(failed) ?? .loading
    }
}

/// The text for an unavailable record.
func companionChangeUnavailableText(_ reason: String) -> String {
    reason == "redacted" ? "This was later forgotten, so it isn't shown." : "This change is too old to show."
}

/// The JSON object in a tool payload, unwrapping an MCP `content: [{type:"text", text}]` result.
private func changePayloadObject(_ text: String?) -> [String: Any]? {
    guard let text, let data = text.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    if let content = object["content"] as? [[String: Any]] {
        for part in content {
            if let inner = part["text"] as? String, let nested = changePayloadObject(inner) { return nested }
        }
    }
    return object
}

/// The `change_id` an R10 tool result carries (also inside MCP text content), else nil.
func companionChangeID(fromToolOutput output: String?) -> String? {
    if let object = changePayloadObject(output) {
        if let id = object["change_id"] as? String, !id.isEmpty { return id }
        if let change = object["change"] as? [String: Any], let id = change["id"] as? String, !id.isEmpty { return id }
    }
    // A wrapped or clipped result: look for `"change_id":"chg_…"` in the raw (possibly escaped) text.
    guard let output, let range = output.range(of: "change_id") else { return nil }
    let rest = output[range.upperBound...].drop { $0 == "\"" || $0 == "\\" || $0 == " " || $0 == ":" }
    let id = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    return id.hasPrefix("chg_") ? String(id) : nil
}

/// The call's own input as "Requested change" text: the written text (`append`, `body`, `text`)
/// alone, else `key: value` lines. Plumbing keys (caller token, the companion's thread) are left out.
func companionRequestedChange(input: String?) -> String? {
    guard let object = changePayloadObject(input) else { return nil }
    for key in ["append", "body", "text"] {
        if let text = object[key] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
    }
    let skipped: Set<String> = ["caller_token", "thread_id", "companion_id", "intent_id"]
    let lines = object.keys.sorted().compactMap { key -> String? in
        guard !skipped.contains(key) else { return nil }
        let value: String
        switch object[key] {
        case let text as String: value = text
        case let number as NSNumber:
            value = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "yes" : "no") : number.stringValue
        case let list as [Any]: value = list.map { "\($0)" }.joined(separator: ", ")
        default: return nil
        }
        return value.isEmpty ? nil : key.replacingOccurrences(of: "_", with: " ") + ": " + value
    }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
}

/// The chip's event as a change reference (title without its emoji).
func companionChangeRef(_ row: ChatRow, title: String) -> CompanionChangeRef {
    let name = [row.tool?.title ?? "", row.tool?.kind ?? "", row.tool?.summary ?? ""].joined(separator: " ").lowercased()
    // A forgotten memory's text is never shown again (R10 privacy), not even as the request.
    let forget = name.contains("forget")
    let clean = title.replacingOccurrences(of: "✏️ ", with: "").replacingOccurrences(of: "📌 ", with: "")
        .replacingOccurrences(of: "🧹 ", with: "").replacingOccurrences(of: "🧩 ", with: "")
    return CompanionChangeRef(title: clean, toolCallID: row.tool?.id ?? "",
                              changeID: companionChangeID(fromToolOutput: row.tool?.output) ?? "",
                              createdAtMs: row.created_at_ms,
                              requested: forget ? nil : companionRequestedChange(input: row.tool?.input))
}

/// The record's own summary, else the file it touched.
func companionChangeSummaryLine(_ change: CompanionChange) -> String? {
    if !change.summary.isEmpty { return change.summary }
    return change.file.isEmpty ? nil : change.file
}

/// "Dec 7, 2026 at 12:09 PM" for a record's time.
func companionChangeTimeText(_ ms: Int64?) -> String? {
    guard let ms, ms > 0 else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(ms) / 1000).formatted(date: .abbreviated, time: .shortened)
}

// MARK: - Model

extension CompanionModel {
    /// The core's `companion_change:<key>` view for `ref`, once loaded.
    func changeView(_ ref: CompanionChangeRef) -> CompanionChangeView? {
        guard companionChangeDetailSupported, !ref.key.isEmpty else { return nil }
        return panel(ref.selector, CompanionChangeView.self)
    }

    /// Asks the core for `ref`'s record; returns the failure code (`unsupported` for an older host), nil on success.
    func loadChange(_ ref: CompanionChangeRef, context: CompanionChangeContext) async -> String? {
        guard companionChangeDetailSupported else { return "unsupported" }
        // `EventCompanionChangeLoad`: workspace/thread are required for a tool-call lookup.
        var params: [String: JSONValue] = ["companion_id": .string(context.companionID)]
        if !ref.changeID.isEmpty { params["change_id"] = .string(ref.changeID) }
        else if !ref.toolCallID.isEmpty {
            params["tool_call_id"] = .string(ref.toolCallID)
            params["workspace_id"] = .string(context.workspaceID)
            params["thread_id"] = .string(context.threadID)
        } else { return "unsupported" }
        return await performCode(.changeLoad, params)
    }
}

// MARK: - Views

/// A self-change chip's look (a capsule); the caller makes it a button.
struct CompanionChangeChipLabel: View {
    let text: String
    var lineLimit = 1

    var body: some View {
        Text(text).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(lineLimit)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(VerdeTheme.accent.opacity(0.08), in: Capsule())
    }
}

/// A tappable chip that opens its change sheet. `action` (Open Memory/Rules) moves into the sheet.
struct CompanionChangeChipButton<Content: View>: View {
    let ref: CompanionChangeRef
    let context: CompanionChangeContext
    var spoken: String
    var actionLabel: String?
    var action: (() -> Void)?
    var identifier: String
    @ViewBuilder let label: () -> Content
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: { label().frame(minHeight: 44).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel(spoken + ", show what changed")
            .accessibilityHint("Opens what this change added or removed.")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier(identifier)
            .sheet(isPresented: $showing) {
                CompanionChangeSheet(ref: ref, context: context, actionLabel: actionLabel, action: action)
            }
    }
}

/// The record of one change: header (what, when), the lines, and the chip's own action.
struct CompanionChangeSheet: View {
    let ref: CompanionChangeRef
    let context: CompanionChangeContext
    var actionLabel: String?
    var action: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var loadCode: String?
    @State private var attempt = 0
    @State private var copied = false

    var body: some View {
        let view = context.model.changeView(ref)
        let phase = companionChangePhase(supported: companionChangeDetailSupported, view: view, loadCode: loadCode)
        let change: CompanionChange? = phase == .ready ? view?.change : nil
        let lines = companionChangeLines(change)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header(change)
                    content(phase, change: change, lines: lines)
                    if let actionLabel, let action {
                        Button { dismiss(); action() } label: {
                            Text(actionLabel).font(VerdeTheme.ui(14, bold: true)).frame(minHeight: 44)
                        }
                        .foregroundStyle(VerdeTheme.accent)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(VerdeTheme.background)
            .navigationTitle("What changed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                if !lines.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button(copied ? "Copied" : "Copy") {
                            UIPasteboard.general.string = companionChangeCopyText(lines)
                            copied = true
                        }
                        .accessibilityLabel("Copy what changed")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task(id: attempt) { await load() }
    }

    private func header(_ change: CompanionChange?) -> some View {
        var when = ref.createdAtMs
        if let at = change?.created_at_ms, at > 0 { when = at }
        return VStack(alignment: .leading, spacing: 2) {
            Text(ref.title).font(VerdeTheme.ui(16, bold: true)).foregroundStyle(VerdeTheme.text)
                .textSelection(.enabled)
            if let time = companionChangeTimeText(when) {
                Text(time).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle)
            }
            if let change, let line = companionChangeSummaryLine(change) {
                Text(line).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func content(_ phase: CompanionChangePhase, change: CompanionChange?, lines: [CompanionChangeLine]) -> some View {
        switch phase {
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                Text("Loading what changed…").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
            }
        case .error:
            VStack(alignment: .leading, spacing: 6) {
                Text("Couldn't load what changed.").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.warning)
                    .textSelection(.enabled)
                Button("Try again") { loadCode = nil; attempt += 1 }
                    .font(VerdeTheme.ui(13, bold: true)).foregroundStyle(VerdeTheme.accent).frame(minHeight: 44)
            }
        case .unavailable(let reason):
            Text(companionChangeUnavailableText(reason)).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                .textSelection(.enabled)
        case .legacy:
            VStack(alignment: .leading, spacing: 8) {
                Text(companionChangeLegacyText).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                    .textSelection(.enabled)
                if let requested = ref.requested {
                    Text("Requested change").font(VerdeTheme.ui(12, bold: true)).foregroundStyle(VerdeTheme.subtle)
                    Text(verbatim: requested).font(VerdeTheme.mono(12)).foregroundStyle(VerdeTheme.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 6))
                        .textSelection(.enabled)
                        .contextMenu {
                            Button { UIPasteboard.general.string = requested } label: { Label("Copy", systemImage: "doc.on.doc") }
                        }
                }
            }
        case .ready:
            if lines.isEmpty {
                Text("Nothing changed in the text.").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in lineView(line) }
                }
                .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 6))
                .contextMenu {
                    Button { UIPasteboard.general.string = companionChangeCopyText(lines) } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
                if change?.pending == true {
                    Text("Waiting for your approval.").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning)
                }
                if change?.truncated == true {
                    Text("Showing the first part of this change.").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle)
                }
            }
        }
    }

    private func lineView(_ line: CompanionChangeLine) -> some View {
        let color: Color
        switch line.kind {
        case .add: color = VerdeTheme.diffAdd
        case .remove: color = VerdeTheme.danger
        case .context: color = VerdeTheme.muted
        }
        let spoken: String
        switch line.kind {
        case .add: spoken = "Added: " + line.text
        case .remove: spoken = "Removed: " + line.text
        case .context: spoken = line.text
        }
        return Text(verbatim: line.prefix + line.text)
            .font(VerdeTheme.mono(12))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(line.kind == .context ? Color.clear : color.opacity(0.12))
            .textSelection(.enabled)
            .accessibilityLabel(spoken)
    }

    private func load() async {
        guard companionChangeDetailSupported else { return }
        // Always asked: the core answers a cached record without an RPC and re-reads a stale one
        // behind it (`refreshing`), so a later redaction shows on reopening.
        loadCode = await context.model.loadChange(ref, context: context)
    }
}
