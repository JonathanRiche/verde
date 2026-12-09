import SwiftUI
import Observation

/// Plain-text editing of a file opened from the Files tab. The whole edited text goes to the
/// host through the core (`workspace_file_save`) with the `sha256` of the read it started from;
/// the host answers `conflict` when the file changed since, and Overwrite saves again with
/// `overwrite` (the core re-reads the current hash). File contents are never logged.

/// The Files-tab file a save goes to: (root id, root-relative path) in one workspace.
struct FileEditTarget: Equatable {
    let workspaceID: String
    let root: String
    let path: String
}

/// What a successful save wrote, and its hash: the base for the next save.
struct FileSaved: Equatable {
    let text: String
    let sha256: String
}

/// Save failures after which this device can't save the file at all; Edit is hidden afterwards.
let fileEditBlockingCodes: Set<String> = ["scope_denied", "unsupported", "method_not_found"]

/// Inline text of a failed save (the core's `error.message`, which is written for people).
func fileSaveErrorText(_ error: LocalError?) -> String {
    let message = error?.message.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return message.isEmpty ? "Couldn't save this file. Your changes are still here." : message
}

/// The edit session of one viewer: the draft, its base hash and the save in flight. Every failure
/// keeps the draft; `conflict` asks Reload or Overwrite.
@MainActor @Observable
final class FileEditor {
    let target: FileEditTarget
    private(set) var editing = false
    var draft = ""
    /// The text editing started from (the host's version as last read or saved).
    private(set) var original = ""
    /// `sha256` of `original`, sent as `base_sha256`.
    private(set) var base: String?
    private(set) var saving = false
    /// Inline message of the last failed save.
    private(set) var error: String?
    /// `scope_denied` / `unsupported`: no saving from this device; Edit stays hidden.
    private(set) var blocked = false
    /// The host refused the save because the file changed on the computer.
    var conflict = false
    /// Cancel with unsaved changes asks before discarding them.
    var confirmDiscard = false

    @ObservationIgnored private let sendEvent: (Event) async throws -> Void
    @ObservationIgnored private let queryData: (String) async throws -> Data
    @ObservationIgnored private let wait: Duration

    /// `wait` covers an overwrite's hash read plus the core's 30 s write timeout.
    init(target: FileEditTarget, wait: Duration = .seconds(75),
         send: @escaping (Event) async throws -> Void, query: @escaping (String) async throws -> Data) {
        self.target = target
        self.wait = wait
        sendEvent = send
        queryData = query
    }

    /// Bound to the host selected when the viewer opened; a host switch fails the save.
    convenience init(browse: BrowseModel, target: FileEditTarget) {
        let hostID = browse.hostID
        self.init(target: target, send: { event in
            guard browse.hostID == hostID, let session = browse.session else { throw CoreBridgeError.closed }
            await session.start()
            guard let host = session.host else { throw CoreBridgeError.closed }
            try await host.send(event)
        }, query: { selector in
            guard browse.hostID == hostID, let host = browse.session?.host else { throw CoreBridgeError.closed }
            return try await host.query(selector)
        })
    }

    /// The viewer shows complete text the core marked editable (`can_edit`, carried as `base`):
    /// plain text, code, markdown, HTML, or SVG source; never raster images, PDFs, audio, or cut reads.
    static func offers(path: String, text: String?, base: String?, partial: Bool) -> Bool {
        guard text != nil, !partial, let base, !base.isEmpty else { return false }
        return [.text, .markdown, .html, .svg].contains(ViewerKind.of(path))
    }

    /// Edit is shown: the file qualifies and no save said this device can't edit.
    func canBegin(path: String, text: String?, base: String?, partial: Bool) -> Bool {
        !blocked && !editing && Self.offers(path: path, text: text, base: base, partial: partial)
    }

    /// The draft differs from the text editing started from.
    var dirty: Bool { editing && draft != original }
    var canSave: Bool { editing && dirty && !saving && !blocked && base != nil }

    func begin(text: String, base: String) {
        guard !blocked else { return }
        original = text
        draft = text
        self.base = base
        error = nil
        conflict = false
        confirmDiscard = false
        editing = true
    }

    /// Cancel / Escape: leaves edit mode at once when nothing changed, otherwise asks first
    /// (`confirmDiscard`).
    func cancel() {
        guard editing, !saving else { return }
        if dirty { confirmDiscard = true; return }
        finish()
    }

    /// "Discard" in the unsaved-changes prompt.
    func discard() {
        guard !saving else { return }
        finish()
    }

    /// Conflict → Reload: drops the draft; the viewer re-reads the file.
    func reload() {
        guard !saving else { return }
        finish()
    }

    /// Saves the draft over the version it started from. Nil unless the host wrote it.
    func save() async -> FileSaved? {
        guard canSave else { return nil }
        return await submit(overwrite: false)
    }

    /// Conflict → Overwrite: saves the draft over whatever the computer has now.
    func overwrite() async -> FileSaved? {
        conflict = false
        guard editing, !saving, !blocked else { return nil }
        return await submit(overwrite: true)
    }

    private func finish() {
        editing = false
        draft = ""
        original = ""
        base = nil
        error = nil
        conflict = false
        confirmDiscard = false
    }

    private func submit(overwrite: Bool) async -> FileSaved? {
        let content = draft
        let id = UUID().uuidString
        saving = true
        error = nil
        conflict = false
        confirmDiscard = false
        defer { saving = false }
        do {
            try await sendEvent(.workspace_file_save(EventWorkspaceFileSave(now_ms: 0, wall_time_ms: 0, intent_id: id,
                workspace_id: target.workspaceID, root: target.root, path: target.path, content: content,
                base_sha256: base, overwrite: overwrite)))
            let deadline = ContinuousClock.now.advanced(by: wait)
            let decoder = JSONDecoder()
            repeat {
                let receipts = try await queryData("operations")
                let operations = try decoder.decode(OperationsQuery.self, from: receipts)
                if let op = operations.data?.items.first(where: { $0.intent_id == id }), op.state != "pending" {
                    guard op.state == "succeeded" else { fail(op.error); return nil }
                    let saved = try await queryData("workspace_file_save")
                    let view = try decoder.decode(ExplorerSaveQuery.self, from: saved).data
                    guard let view, view.workspace_id == target.workspaceID, view.root == target.root, view.path == target.path,
                          let result = view.result, !result.sha256.isEmpty else {
                        self.error = "The host's answer was unreadable. Reload to see what was saved."
                        return nil
                    }
                    finish()
                    return FileSaved(text: content, sha256: result.sha256)
                }
                try await Task.sleep(for: .milliseconds(100))
            } while ContinuousClock.now < deadline
            self.error = "The computer took too long to answer. Your changes are still here; try again."
        } catch is CancellationError {
            self.error = "Saving was interrupted. Your changes are still here; try again."
        } catch {
            self.error = "Couldn't reach the computer. Your changes are still here; try again."
        }
        return nil
    }

    private func fail(_ failure: LocalError?) {
        let code = failure?.code ?? ""
        if code == "conflict" { conflict = true; return }
        if fileEditBlockingCodes.contains(code) { blocked = true }
        error = fileSaveErrorText(failure)
    }
}

/// Typing pause before the editor's text is re-highlighted.
let fileEditHighlightDelay: Duration = .milliseconds(250)

/// The editable file text in the viewer's syntax palette: no autocorrection, capitalisation or
/// smart punctuation. Colours stay attached to the text while typing (new text is plain) and are
/// recomputed shortly after typing pauses. ⌘S saves and Escape cancels from inside the text view too.
struct FileEditText: UIViewRepresentable {
    @Binding var text: String
    /// False while a save is in flight: the text stays selectable but can't change.
    let editable: Bool
    /// The viewer's syntax ranges for the starting `text` (UTF-16).
    var syntax: [DiffRange] = []
    /// Syntax ranges for newer text; nil when it can't be highlighted.
    var highlight: ((String) async -> [DiffRange]?)? = nil
    let onSave: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> EditorTextView {
        let view = EditorTextView()
        view.delegate = context.coordinator
        view.font = Self.font
        view.backgroundColor = UIColor(VerdeTheme.background)
        view.textColor = UIColor(VerdeTheme.text)
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.inlinePredictionType = .no
        view.allowsEditingTextAttributes = false
        view.dataDetectorTypes = []
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.accessibilityLabel = "File text"
        view.accessibilityIdentifier = "file-editor"
        view.attributedText = fileAttributedText(text, syntax: syntax, font: Self.font)
        view.typingAttributes = Self.plain
        view.onSave = onSave
        view.onCancel = onCancel
        // A hardware keyboard types straight into the file once Edit is chosen.
        DispatchQueue.main.async { view.becomeFirstResponder() }
        return view
    }

    func updateUIView(_ view: EditorTextView, context: Context) {
        context.coordinator.parent = self
        view.onSave = onSave
        view.onCancel = onCancel
        // Only an outside change (not the user's own typing) replaces the text, keeping the caret.
        if (view.text ?? "") != text {
            view.attributedText = fileAttributedText(text, syntax: [], font: Self.font)
            view.typingAttributes = Self.plain
            context.coordinator.scheduleHighlight(view)
        }
    }

    static let font = UIFont(name: "JetBrainsMonoNF-Regular", size: 13) ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
    /// Attributes of uncoloured text; typed characters use them instead of their neighbour's colour.
    static var plain: [NSAttributedString.Key: Any] { [.font: font, .foregroundColor: UIColor(VerdeTheme.text)] }

    static func dismantleUIView(_ view: EditorTextView, coordinator: Coordinator) { coordinator.pending?.cancel() }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var parent: FileEditText
        init(_ parent: FileEditText) { self.parent = parent }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool { parent.editable }
        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
            scheduleHighlight(textView)
        }
        func textViewDidChangeSelection(_ textView: UITextView) { textView.typingAttributes = FileEditText.plain }

        var pending: Task<Void, Never>?
        /// Re-colours the text once typing pauses, without touching the text or the caret.
        func scheduleHighlight(_ textView: UITextView) {
            pending?.cancel()
            guard let highlight = parent.highlight else { return }
            pending = Task { @MainActor [weak textView] in
                try? await Task.sleep(for: fileEditHighlightDelay)
                guard !Task.isCancelled, let snapshot = textView?.text else { return }
                guard let ranges = await highlight(snapshot), !Task.isCancelled, let textView,
                      textView.text == snapshot, textView.markedTextRange == nil else { return }
                applyFileSyntax(textView.textStorage, ranges)
            }
        }
    }
}

/// A text view whose key commands reach Save/Cancel while it holds the keyboard.
final class EditorTextView: UITextView {
    var onSave: (() -> Void)?
    var onCancel: (() -> Void)?

    override var keyCommands: [UIKeyCommand]? {
        let save = UIKeyCommand(input: "s", modifierFlags: .command, action: #selector(saveCommand))
        save.wantsPriorityOverSystemBehavior = true
        var commands = (super.keyCommands ?? []) + [save]
        // Escape first ends an input-method composition.
        if markedTextRange == nil {
            let cancel = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(cancelCommand))
            cancel.wantsPriorityOverSystemBehavior = true
            commands.append(cancel)
        }
        return commands
    }

    @objc private func saveCommand() { onSave?() }
    @objc private func cancelCommand() { onCancel?() }
}

/// Replaces the colours of `storage` with `ranges` (UTF-16), leaving its text, font and the
/// selection alone.
func applyFileSyntax(_ storage: NSTextStorage, _ ranges: [DiffRange]) {
    let length = storage.length
    storage.beginEditing()
    storage.addAttribute(.foregroundColor, value: UIColor(VerdeTheme.text), range: NSRange(location: 0, length: length))
    for range in ranges where range.start < range.end && range.end <= length {
        if let color = tokenColor(range.kind) {
            storage.addAttribute(.foregroundColor, value: UIColor(color), range: NSRange(location: range.start, length: range.end - range.start))
        }
    }
    storage.endEditing()
}

/// UTF-8 bytes per highlight request: well under the core's 64 KiB text budget even after JSON escaping.
let highlightChunkBytes = 30 * 1024
/// Largest text (UTF-16 units) highlighted at all, in `highlightChunkBytes` pieces.
let maxHighlightUnits = 1024 * 1024

/// A piece of a file sent to the core on its own: `base` is its UTF-8 byte offset in the file.
struct HighlightChunk: Equatable {
    let base: UInt64
    let text: String
}

/// Splits `text` into whole-line pieces of at most `maxBytes` UTF-8 bytes (a longer single line is
/// its own piece), so files over the core's budget are highlighted piece by piece. Line-based
/// languages color exactly as in one call; a tree-sitter language loses only context across a cut.
func highlightChunks(_ text: String, maxBytes: Int = highlightChunkBytes) -> [HighlightChunk] {
    var out: [HighlightChunk] = []
    let utf8 = text.utf8
    var chunkStart = utf8.startIndex
    var chunkBytes = 0
    var base: UInt64 = 0
    var lineStart = utf8.startIndex
    // Lines end after their newline byte (bytes, not Characters: "\r\n" is one Character).
    while lineStart < utf8.endIndex {
        let lineEnd = utf8[lineStart...].firstIndex(of: 10).map { utf8.index(after: $0) } ?? utf8.endIndex
        let lineBytes = utf8.distance(from: lineStart, to: lineEnd)
        if chunkBytes > 0, chunkBytes + lineBytes > maxBytes {
            out.append(HighlightChunk(base: base, text: String(text[chunkStart..<lineStart])))
            base += UInt64(chunkBytes)
            chunkStart = lineStart
            chunkBytes = 0
        }
        chunkBytes += lineBytes
        lineStart = lineEnd
    }
    if chunkBytes > 0 { out.append(HighlightChunk(base: base, text: String(text[chunkStart...]))) }
    return out
}
