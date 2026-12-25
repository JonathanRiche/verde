import SwiftUI
import UIKit

/*
 * R2 panel pieces (mockup v3 §4 right panel, §6 tabs): needs-you cards with their actions, activity
 * rows and the memory editor. Card text and memory bodies are user content: selectable, never logged.
 */

/// The buttons a card offers, in order (pure, for tests and VoiceOver).
func companionCardActions(_ card: CompanionNeedsYouCard, name: String) -> [String] {
    switch card.cardKind {
    // A cut request can be refused here, but only the chat shows what an approval would allow.
    case .approval?: return (card.cut ? ["Deny"] : ["Approve", "Deny"]) + (card.thread_id.isEmpty ? [] : ["Open"])
    case .workspaceRequest?: return ["Allow once", "Add to \(name)'s workspaces", "Deny"]
    case .routineProposal?, .selfChange?: return ["Approve", "Deny"]
    case .decision?: return (card.thread_id.isEmpty ? [] : ["Open"]) + ["Snooze", "Dismiss"]
    case .blocked?, nil: return card.thread_id.isEmpty ? [] : ["Open"]
    }
}

/// The card's heading.
func companionCardTitle(_ card: CompanionNeedsYouCard, name: String) -> String {
    switch card.cardKind {
    case .approval?: return card.title.isEmpty ? "Approval needed" : card.title
    case .workspaceRequest?: return "\(name) wants a new workspace" + (card.workspace_label.isEmpty ? "" : ": " + card.workspace_label)
    case .routineProposal?: return "Proposed routine" + (card.title.isEmpty ? "" : ": " + card.title)
    case .selfChange?: return card.title.isEmpty ? "\(name) wants more independence" : "\(name) wants to change: " + card.title
    case .decision?: return card.title.isEmpty ? "Decision needed" : "Decision: " + card.title
    case .blocked?, nil: return card.title.isEmpty ? "Needs your input" : card.title
    }
}

/// One needs-you card with its actions.
struct CompanionNeedsYouCardView: View {
    let card: CompanionNeedsYouCard
    let name: String
    let model: CompanionModel
    let open: (BrowseRoute) -> Void
    var report: (String?) -> Void = { _ in }
    @State private var working = false

    private var companionID: String { card.companion_id.isEmpty ? (model.active?.id ?? "") : card.companion_id }

    private var tint: Color {
        switch card.cardKind {
        case .blocked?: return VerdeTheme.danger
        default: return VerdeTheme.warning
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(companionCardTitle(card, name: name)).font(VerdeTheme.ui(14, bold: true)).textSelection(.enabled)
            let place: String = card.host.map { "On " + $0.placeLabel } ?? ""
            let detail = [
                place,
                card.summary,
                card.reason,
                card.reason.isEmpty && !card.waiting_on.isEmpty ? "Waiting: " + card.waiting_on : "",
                card.reason.isEmpty ? card.relevance : "",
                card.schedule.isEmpty ? "" : "Schedule: " + card.schedule,
                card.prompt,
            ].filter { !$0.isEmpty }
            ForEach(Array(detail.enumerated()), id: \.offset) { _, line in
                // The computer keeps an approval's text short and says when it is cut, so nothing more is cut here.
                Text(line).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                    .lineLimit(card.cardKind == .approval ? nil : 6).textSelection(.enabled)
            }
            HStack(spacing: 8) { actions }
                .disabled(working)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(tint.opacity(0.6)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-needs-card")
    }

    @ViewBuilder private var actions: some View {
        switch card.cardKind {
        case .approval?:
            if !card.cut { button("Approve", primary: true) { await model.decide(card, .approve) } }
            button("Deny") { await model.decide(card, .deny) }
            if !card.thread_id.isEmpty { openButton }
        case .workspaceRequest?:
            button("Allow once", primary: true) { await model.resolveAccess(companionID, requestID: card.request_id, action: .allowOnce) }
            button("Add to \(name)'s workspaces") { await model.resolveAccess(companionID, requestID: card.request_id, action: .add) }
            button("Deny") { await model.resolveAccess(companionID, requestID: card.request_id, action: .deny) }
        case .routineProposal?:
            button("Approve", primary: true) { await model.resolveRoutine(companionID, scheduleID: card.schedule_id, approve: true) }
            button("Deny") { await model.resolveRoutine(companionID, scheduleID: card.schedule_id, approve: false) }
        case .selfChange?:
            button("Approve", primary: true) { await model.resolveSelfChange(companionID, requestID: card.request_id, approve: true) }
            button("Deny") { await model.resolveSelfChange(companionID, requestID: card.request_id, approve: false) }
        case .decision?:
            let decisionID = card.decision_id.isEmpty ? card.id : card.decision_id
            if !card.thread_id.isEmpty { openButton }
            button("Snooze") { await model.updateDecision(companionID, decisionID: decisionID, action: "snooze", snoozeMs: 2 * 60 * 60 * 1000) }
            button("Dismiss") { await model.updateDecision(companionID, decisionID: decisionID, action: "dismiss") }
        case .blocked?, nil:
            if !card.thread_id.isEmpty { openButton }
        }
    }

    private var openButton: some View {
        Button("Open") { open(.thread(workspace: card.workspace_id, thread: card.thread_id)) }
            .buttonStyle(TonalButtonStyle(fullWidth: false))
            .accessibilityHint("Opens the chat.")
    }

    private func button(_ title: String, primary: Bool = false, _ action: @escaping () async -> String?) -> some View {
        Button(title) {
            Task {
                working = true
                let error = await action()
                working = false
                report(error)
            }
        }
        .modifier(CardButtonStyle(primary: primary))
    }
}

private struct CardButtonStyle: ViewModifier {
    let primary: Bool
    func body(content: Content) -> some View {
        if primary { content.buttonStyle(PrimaryButtonStyle(fullWidth: false, horizontalPadding: 12)) }
        else { content.buttonStyle(TonalButtonStyle(fullWidth: false)) }
    }
}

/// One activity event: what happened, when, and its chat when it has one.
struct CompanionActivityRow: View {
    let event: CompanionActivityEvent
    let workspace: String?
    let open: () -> Void

    private var icon: String {
        switch event.kind {
        case "wake": return "sun.max"
        case "chat_opened": return "bubble.left.and.bubble.right"
        case "crew_result": return "checkmark.circle"
        case "routine_run": return "clock"
        case "approval_requested", "approval_resolved": return "hand.raised"
        case "error": return "exclamationmark.triangle"
        default: return "circle"
        }
    }

    var body: some View {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let detail = rowSubtitle([workspace, event.outcome.isEmpty ? nil : event.outcome.replacingOccurrences(of: "_", with: " "),
                                  event.ts_ms > 0 ? agoLabel(event.ts_ms, now) : nil])
        let content = HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(event.kind == "error" ? VerdeTheme.danger : VerdeTheme.muted)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.summary.isEmpty ? event.kind : event.summary).font(VerdeTheme.ui(13)).lineLimit(3)
                if let detail { Text(detail).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle) }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        if event.thread_id.isEmpty || event.workspace_id.isEmpty {
            content.textSelection(.enabled).accessibilityElement(children: .combine)
        } else {
            Button(action: open) { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the chat.")
                .contextMenu { Button("Copy") { UIPasteboard.general.string = event.summary } }
        }
    }
}

/// A memory file being edited.
struct CompanionMemoryFile: Identifiable, Equatable {
    var file: String
    var title: String
    var body: String
    /// The version `body` is; empty on a host that doesn't report one.
    var fingerprint = ""
    var id: String { file }

    /// The same file as `view` has it now (empty when a topic is gone).
    func current(in view: CompanionMemoryView) -> CompanionMemoryFile {
        var now = self
        switch file {
        case "soul": (now.body, now.fingerprint) = (view.soul, view.fingerprints.soul)
        case "user": (now.body, now.fingerprint) = (view.user, view.fingerprints.user)
        case "memory": (now.body, now.fingerprint) = (view.memory, view.fingerprints.memory)
        default:
            let topic = view.topics.first { "topics/\($0.name)" == file }
            (now.body, now.fingerprint) = (topic?.body ?? "", topic?.fingerprint ?? "")
        }
        return now
    }

    /// `companion_memory_write` fields: the text, and the version it was edited from when known.
    func params(companionID: String, text: String) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["id": .string(companionID), "file": .string(file), "body": .string(text)]
        if !fingerprint.isEmpty { params["expected_fingerprint"] = .string(fingerprint) }
        return params
    }
}

/// The draft of one memory file being edited. Saves name the version the draft started from, so a
/// save can't replace something the companion wrote meanwhile; that refusal keeps the draft.
@MainActor @Observable final class CompanionMemoryDraft {
    typealias Write = (_ base: CompanionMemoryFile, _ text: String) async -> String?
    typealias Refresh = () async -> String?
    /// The file as the loaded view has it now; nil while that view is missing or loading.
    typealias Current = () -> CompanionMemoryFile?

    static let limit = 64 * 1024

    var text: String
    /// What the draft started from; background reads never move it.
    private(set) var base: CompanionMemoryFile
    private(set) var saving = false
    private(set) var conflict = false
    private(set) var error: String?
    @ObservationIgnored private let write: Write
    @ObservationIgnored private let refresh: Refresh
    @ObservationIgnored private let current: Current
    @ObservationIgnored private let step: Duration

    init(file: CompanionMemoryFile, step: Duration = .milliseconds(50),
         write: @escaping Write, refresh: @escaping Refresh, current: @escaping Current) {
        base = file
        text = file.body
        self.step = step
        self.write = write
        self.refresh = refresh
        self.current = current
    }

    convenience init(model: CompanionModel, companionID: String, file: CompanionMemoryFile) {
        self.init(file: file, write: { base, text in await model.writeMemory(companionID, base, text: text) },
                  refresh: { await model.perform(.memoryRefresh, ["id": .string(companionID)]) },
                  current: {
                      guard let view = model.memoryView, view.companion_id == companionID, view.loaded else { return nil }
                      return file.current(in: view)
                  })
    }

    /// Text typed but not saved.
    var unsaved: Bool { text != base.body }
    var canSave: Bool { !saving && unsaved && text.utf8.count <= Self.limit }

    /// Saves the draft; true once it is saved (the editor then closes).
    func save() async -> Bool {
        saving = true
        defer { saving = false }
        let code = await write(base, text)
        conflict = code == "memory_conflict"
        error = code.map { companionErrorText($0) }
        guard code == nil else { return false }
        _ = await refresh()
        return true
    }

    /// Replaces the draft with the file as the companion left it.
    func reload() async {
        saving = true
        defer { saving = false }
        if let failed = await refresh() {
            error = failed
            return
        }
        // The view can trail the finished read by a moment.
        var now = base
        for _ in 0..<20 {
            guard let shown = current() else { return }
            now = shown
            if now.fingerprint != base.fingerprint { break }
            try? await Task.sleep(for: step)
        }
        base = now
        text = now.body
        conflict = false
        error = nil
    }
}

/// Read and edit one memory file (`companion.memory.write`, at most 64 KB). The save names the version
/// the draft started from, so it can't replace something the companion wrote meanwhile. Unsaved text
/// only goes away through Save, Reload or a confirmed Cancel.
struct CompanionMemoryEditor: View {
    @State private var draft: CompanionMemoryDraft
    @State private var confirmDiscard = false
    @Environment(\.dismiss) private var dismiss

    init(model: CompanionModel, companionID: String, file: CompanionMemoryFile) {
        _draft = State(initialValue: CompanionMemoryDraft(model: model, companionID: companionID, file: file))
    }

    init(draft: CompanionMemoryDraft) {
        _draft = State(initialValue: draft)
    }

    var body: some View {
        @Bindable var draft = draft
        NavigationStack {
            VStack(spacing: 0) {
                if let error = draft.error {
                    Text(error).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                if draft.conflict {
                    Button("Reload, drop my draft") { Task { await draft.reload() } }
                        .buttonStyle(TonalButtonStyle(fullWidth: false)).disabled(draft.saving)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 8)
                        .accessibilityIdentifier("companion-memory-reload")
                }
                TextEditor(text: $draft.text).font(VerdeTheme.mono(13)).padding(.horizontal, 8)
                    .accessibilityLabel(draft.base.title)
                    .accessibilityIdentifier("companion-memory-editor")
                Text(companionEditorSizeText(draft.text)).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle)
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(8)
            }
            .background(VerdeTheme.background)
            .navigationTitle(draft.base.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { BarButton("Cancel", action: cancel).keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    BarButton("Save", bold: true) { Task { if await draft.save() { dismiss() } } }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!draft.canSave)
                }
            }
            .alert("Discard your changes?", isPresented: $confirmDiscard) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
        }
        .tint(VerdeTheme.accent)
        // Swiping the sheet down must not drop unsaved text.
        .interactiveDismissDisabled(draft.unsaved)
    }

    private func cancel() {
        if draft.unsaved { confirmDiscard = true } else { dismiss() }
    }
}
