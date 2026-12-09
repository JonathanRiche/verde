import XCTest
import UIKit
@testable import VerdeApp

@MainActor
final class FileEditorTests: XCTestCase {
    private let baseHash = String(repeating: "a", count: 64)
    private let target = FileEditTarget(workspaceID: "w", root: "home", path: "src/a.swift")

    /// Records `workspace_file_save` intents and answers each with the next scripted receipt.
    @MainActor private final class Fake {
        let target: FileEditTarget
        var saves: [EventWorkspaceFileSave] = []
        /// Receipt of each save in order; the last one repeats.
        var receipts: [(state: String, error: LocalError?)] = [("succeeded", nil)]
        var savedHash = String(repeating: "b", count: 64)
        init(target: FileEditTarget) { self.target = target }

        func query(_ selector: String) throws -> Data {
            switch selector {
            case "operations":
                let items = saves.enumerated().map { index, save in
                    let receipt = receipts[min(index, receipts.count - 1)]
                    return CoreOperation(intent_id: save.intent_id, state: receipt.state, error: receipt.error)
                }
                return try JSONEncoder().encode(OperationsQuery(api_version: 1, revision: "1", data: OperationsView(items: items), error: nil))
            case "workspace_file_save":
                let size = UInt64(saves.last?.content.utf8.count ?? 0)
                let view = ExplorerSaveView(workspace_id: target.workspaceID, root: target.root, path: target.path,
                                            result: ExplorerWriteResult(root: target.root, path: target.path, size: size, sha256: savedHash))
                return try JSONEncoder().encode(ExplorerSaveQuery(api_version: 1, revision: "1", data: view, error: nil))
            default:
                throw CoreBridgeError.closed
            }
        }

        func editor(wait: Duration = .seconds(5)) -> FileEditor {
            FileEditor(target: target, wait: wait, send: { event in
                guard case .workspace_file_save(let save) = event else { return XCTFail("Only saves are sent") }
                self.saves.append(save)
            }, query: { try self.query($0) })
        }
    }

    private func failure(_ code: String, _ message: String, retryable: Bool = false) -> LocalError {
        LocalError(domain: "explorer", code: code, message: message, retryable: retryable)
    }

    private func fileView(kind: String = "text", path: String = "src/a.swift", truncated: Bool = false, canEdit: Bool = true, canLoadFull: Bool = false) -> ExplorerFileView {
        ExplorerFileView(workspace_id: "w", root: "home", path: path,
                         result: ExplorerReadResult(root: "home", path: path, size: 5, kind: kind, encoding: "utf8", content: "hello",
                                                    truncated: truncated, sha256: truncated ? nil : baseHash),
                         can_edit: canEdit, can_load_full: canLoadFull)
    }

    func testEditIsOfferedOnlyForCompleteEditableText() {
        let hello = Data("hello".utf8)
        XCTAssertEqual(readOutcome(fileView()), .bytes(hello, sha256: baseHash))
        XCTAssertEqual(readOutcome(fileView(kind: "markdown", path: "README.md")), .bytes(hello, sha256: baseHash))
        XCTAssertEqual(readOutcome(fileView(canEdit: false)), .bytes(hello))
        guard case .partial(_, let cut)? = readOutcome(fileView(truncated: true, canEdit: false, canLoadFull: true)) else { return XCTFail("A cut read is partial") }
        XCTAssertTrue(cut.canLoadFull)

        for path in ["src/a.swift", "README.md", "Makefile", "notes.txt", "/w/src/main.zig", "logo.svg", "index.html", "report.htm"] {
            XCTAssertTrue(FileEditor.offers(path: path, text: "x", base: baseHash, partial: false), path)
        }
        for path in ["a.png", "doc.pdf", "voice.mp3", "plan.docx"] {
            XCTAssertFalse(FileEditor.offers(path: path, text: "x", base: baseHash, partial: false), path)
        }
        XCTAssertFalse(FileEditor.offers(path: "a.swift", text: "x", base: baseHash, partial: true))
        XCTAssertFalse(FileEditor.offers(path: "a.swift", text: "x", base: nil, partial: false))
        XCTAssertFalse(FileEditor.offers(path: "a.swift", text: "x", base: "", partial: false))
        XCTAssertFalse(FileEditor.offers(path: "a.swift", text: nil, base: baseHash, partial: false))

        let editor = Fake(target: target).editor()
        XCTAssertTrue(editor.canBegin(path: "a.swift", text: "x", base: baseHash, partial: false))
        editor.begin(text: "x", base: baseHash)
        XCTAssertFalse(editor.canBegin(path: "a.swift", text: "x", base: baseHash, partial: false), "No second Edit while editing")
    }

    func testSaveSendsTheBaseHashAndKeepsTheNewHashForTheNextSave() async throws {
        let fake = Fake(target: target)
        let editor = fake.editor()
        editor.begin(text: "let a = 1\n", base: baseHash)
        XCTAssertTrue(editor.editing)
        XCTAssertFalse(editor.dirty)
        XCTAssertFalse(editor.canSave, "Save is disabled while unchanged")
        let unchanged = await editor.save()
        XCTAssertNil(unchanged)
        XCTAssertTrue(fake.saves.isEmpty)

        editor.draft = "let a = 2\n"
        XCTAssertTrue(editor.canSave)
        let result = await editor.save()
        let saved = try XCTUnwrap(result)
        XCTAssertEqual(saved, FileSaved(text: "let a = 2\n", sha256: fake.savedHash))
        let event = try XCTUnwrap(fake.saves.first)
        XCTAssertEqual(fake.saves.count, 1)
        XCTAssertEqual(event.workspace_id, "w")
        XCTAssertEqual(event.root, "home")
        XCTAssertEqual(event.path, "src/a.swift")
        XCTAssertEqual(event.content, "let a = 2\n")
        XCTAssertEqual(event.base_sha256, baseHash)
        XCTAssertFalse(event.overwrite)
        XCTAssertFalse(editor.editing, "A successful save leaves edit mode")
        XCTAssertFalse(editor.saving)
        XCTAssertNil(editor.error)

        // The viewer shows the saved text in place, with the new hash as the next base.
        let model = FileViewerModel()
        await model.applySaved(saved, path: "src/a.swift")
        XCTAssertEqual(model.text, "let a = 2\n")
        XCTAssertEqual(model.editBase, fake.savedHash)
        XCTAssertNil(model.syntax)
        XCTAssertNil(model.partial)

        editor.begin(text: try XCTUnwrap(model.text), base: try XCTUnwrap(model.editBase))
        editor.draft += "let b = 3\n"
        _ = await editor.save()
        XCTAssertEqual(fake.saves.last?.base_sha256, fake.savedHash)
    }

    func testConflictThenOverwriteSavesTheDraftOverTheComputersVersion() async throws {
        let fake = Fake(target: target)
        fake.receipts = [("failed", failure("conflict", "This file changed on the computer.")), ("succeeded", nil)]
        let editor = fake.editor()
        editor.begin(text: "theirs", base: baseHash)
        editor.draft = "mine"
        let first = await editor.save()
        XCTAssertNil(first)
        XCTAssertTrue(editor.conflict)
        XCTAssertTrue(editor.editing)
        XCTAssertEqual(editor.draft, "mine")
        XCTAssertNil(editor.error, "A conflict asks Reload or Overwrite instead of an inline error")

        let overwritten = await editor.overwrite()
        let saved = try XCTUnwrap(overwritten)
        XCTAssertEqual(saved.text, "mine")
        XCTAssertEqual(fake.saves.count, 2)
        XCTAssertFalse(fake.saves[0].overwrite)
        XCTAssertTrue(fake.saves[1].overwrite)
        XCTAssertEqual(fake.saves[1].content, "mine")
        XCTAssertFalse(editor.conflict)
        XCTAssertFalse(editor.editing)
    }

    func testConflictThenReloadDropsTheDraft() async {
        let fake = Fake(target: target)
        fake.receipts = [("failed", failure("conflict", "This file changed on the computer."))]
        let editor = fake.editor()
        editor.begin(text: "theirs", base: baseHash)
        editor.draft = "mine"
        _ = await editor.save()
        XCTAssertTrue(editor.conflict)

        editor.reload()
        XCTAssertFalse(editor.editing)
        XCTAssertFalse(editor.conflict)
        XCTAssertFalse(editor.dirty)
        XCTAssertEqual(editor.draft, "")
        XCTAssertEqual(fake.saves.count, 1, "Reload sends nothing; the viewer re-reads the file")
        let newer = String(repeating: "c", count: 64)
        XCTAssertTrue(editor.canBegin(path: "src/a.swift", text: "theirs, newer", base: newer, partial: false))
    }

    func testRetryableFailureKeepsTheDraftAndShowsTheMessage() async throws {
        let fake = Fake(target: target)
        fake.receipts = [("failed", failure("offline", "Connect to the host, then try again.", retryable: true)), ("succeeded", nil)]
        let editor = fake.editor()
        editor.begin(text: "a", base: baseHash)
        editor.draft = "b"
        let first = await editor.save()
        XCTAssertNil(first)
        XCTAssertEqual(editor.error, "Connect to the host, then try again.")
        XCTAssertTrue(editor.editing)
        XCTAssertEqual(editor.draft, "b")
        XCTAssertFalse(editor.blocked)
        XCTAssertTrue(editor.canSave, "Save can be retried")

        let retried = await editor.save()
        let saved = try XCTUnwrap(retried)
        XCTAssertEqual(saved.text, "b")
        XCTAssertEqual(fake.saves.map(\.base_sha256), [baseHash, baseHash])
        XCTAssertNil(editor.error)
    }

    func testScopeDeniedAndUnsupportedHideEdit() async {
        for code in ["scope_denied", "unsupported"] {
            let fake = Fake(target: target)
            fake.receipts = [("failed", failure(code, "This device can't edit files."))]
            let editor = fake.editor()
            editor.begin(text: "a", base: baseHash)
            editor.draft = "b"
            _ = await editor.save()
            XCTAssertTrue(editor.blocked, code)
            XCTAssertEqual(editor.error, "This device can't edit files.", code)
            XCTAssertEqual(editor.draft, "b", "The draft stays to copy out: \(code)")
            XCTAssertFalse(editor.canSave, code)
            editor.discard()
            XCTAssertFalse(editor.canBegin(path: "src/a.swift", text: "a", base: baseHash, partial: false), code)
            editor.begin(text: "a", base: baseHash)
            XCTAssertFalse(editor.editing, code)
        }
    }

    func testUnsavedChangesAskBeforeDiscarding() {
        let editor = Fake(target: target).editor()
        editor.begin(text: "a", base: baseHash)
        editor.cancel()
        XCTAssertFalse(editor.editing, "Cancel without changes leaves at once")
        XCTAssertFalse(editor.confirmDiscard)

        editor.begin(text: "a", base: baseHash)
        editor.draft = "ab"
        XCTAssertTrue(editor.dirty)
        editor.cancel()
        XCTAssertTrue(editor.editing)
        XCTAssertTrue(editor.confirmDiscard)
        XCTAssertEqual(editor.draft, "ab")

        editor.confirmDiscard = false // Keep Editing
        XCTAssertTrue(editor.editing)
        editor.draft = "a"
        XCTAssertFalse(editor.dirty, "Typing the original back is not a change")
        editor.draft = "abc"
        editor.cancel()
        editor.discard()
        XCTAssertFalse(editor.editing)
        XCTAssertFalse(editor.confirmDiscard)
        XCTAssertEqual(editor.draft, "")
    }

    func testPendingSaveTimesOutAndKeepsTheDraft() async {
        let fake = Fake(target: target)
        fake.receipts = [("pending", nil)]
        let editor = fake.editor(wait: .milliseconds(250))
        editor.begin(text: "a", base: baseHash)
        editor.draft = "b"
        let saved = await editor.save()
        XCTAssertNil(saved)
        XCTAssertFalse(editor.saving)
        XCTAssertTrue(editor.editing)
        XCTAssertEqual(editor.draft, "b")
        XCTAssertNotNil(editor.error)
        XCTAssertEqual(fileSaveErrorText(nil), "Couldn't save this file. Your changes are still here.")
    }

    func testEditorColoursFollowTheSyntaxPaletteWithoutChangingText() {
        let storage = NSTextStorage(attributedString: fileAttributedText("const x = 1; // hi", syntax: [], font: FileEditText.font))
        applyFileSyntax(storage, [DiffRange(start: 0, end: 5, kind: "keyword"), DiffRange(start: 13, end: 18, kind: "comment"),
                                  DiffRange(start: 40, end: 50, kind: "string")])
        XCTAssertEqual(storage.string, "const x = 1; // hi")
        // Theme colours are dynamic providers: compare them resolved for one appearance, not by identity.
        let traits = UITraitCollection(userInterfaceStyle: .dark)
        let resolved = { (c: UIColor?) in c?.resolvedColor(with: traits) }
        let color = { (i: Int) in resolved(storage.attribute(.foregroundColor, at: i, effectiveRange: nil) as? UIColor) }
        XCTAssertEqual(color(0), resolved(UIColor(tokenColor("keyword")!)))
        XCTAssertEqual(color(6), resolved(UIColor(VerdeTheme.text)))
        XCTAssertEqual(color(14), resolved(UIColor(tokenColor("comment")!)))
        // A second pass replaces the old colours: the keyword is plain once it isn't one.
        applyFileSyntax(storage, [])
        XCTAssertEqual(color(0), resolved(UIColor(VerdeTheme.text)))
        XCTAssertNotNil(storage.attribute(.font, at: 0, effectiveRange: nil))
    }

    func testLargeFilesSplitIntoWholeLinePiecesWithByteOffsets() {
        let text = "aaaa\nbé\ncccc\nd"
        // Lines are 5, 4 ("bé\n" is 4 UTF-8 bytes), 5 and 1 bytes; 9-byte pieces keep whole lines.
        let chunks = highlightChunks(text, maxBytes: 9)
        XCTAssertEqual(chunks, [HighlightChunk(base: 0, text: "aaaa\nbé\n"), HighlightChunk(base: 9, text: "cccc\nd")])
        XCTAssertEqual(chunks.map(\.text).joined(), text)
        // A single line over the budget is its own piece; CRLF lines split after their \n byte.
        XCTAssertEqual(highlightChunks("x\r\nyyyyyyyyyyyy\r\nz", maxBytes: 4).map(\.text), ["x\r\n", "yyyyyyyyyyyy\r\n", "z"])
        XCTAssertEqual(highlightChunks(""), [])
    }
}
