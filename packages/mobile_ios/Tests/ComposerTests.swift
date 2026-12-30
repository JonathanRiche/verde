import Observation
import XCTest
import UIKit
@testable import VerdeApp

@MainActor
final class ComposerTests: XCTestCase {
    func testDelayedSettingShowsImmediatelyAndBlocksSend() async throws {
        let harness = ChatHarness()
        try await harness.launch { $0.holdSelection = true }
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.input.view != nil }
        let model = chat.input
        model.edit("Keep draft", selection: NSRange(location: 10, length: 0))
        model.select(.speed, "on")
        XCTAssertEqual(model.displayedSelection?.speed, "on")
        XCTAssertFalse(model.canSubmit)
        model.submit()
        try await waitUntil { harness.core.events.count { if case .composer_select = $0 { return true }; return false } == 1 }
        XCTAssertNotNil(model.pendingSelection)
        XCTAssertEqual(harness.core.events.count { if case .send = $0 { return true }; return false }, 0)
        try harness.core.completeSelection()
        try await waitUntil { model.pendingSelection == nil }
        XCTAssertEqual(model.view?.selection.speed, "on")
        XCTAssertEqual(model.text, "Keep draft")
        chat.stop(); await harness.close()
    }

    /// What the composer around the field shows is only touched by keys that change it.
    func testPlainKeysLeaveEverythingButTheTextAlone() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.input.view != nil && chat.thread != nil }
        let model = chat.input
        final class Changes { var count = 0 }
        let changes = Changes()
        func watch() {
            withObservationTracking {
                _ = (model.isEmpty, model.hasWords, model.command, model.token, model.notice, model.canReply)
                _ = (model.canSubmit, model.view, model.previews, model.busy)
            } onChange: { changes.count += 1 }
        }
        func edit(_ text: String) { model.edit(text, selection: NSRange(location: (text as NSString).length, length: 0)) }
        edit("H")
        XCTAssertTrue(model.hasWords && !model.isEmpty && model.canSubmit)
        watch()
        edit("He"); edit("Hel"); edit("Hello there")
        model.edit("Hello there", selection: NSRange(location: 2, length: 3))
        XCTAssertEqual(changes.count, 0)
        XCTAssertEqual(model.selection, NSRange(location: 2, length: 3))
        // The same projection again (a save is announced twice) isn't a change either.
        model.adopt(model.view)
        XCTAssertEqual(changes.count, 0)
        edit("   \n")
        XCTAssertEqual(changes.count, 1)
        XCTAssertFalse(model.hasWords || model.isEmpty || model.canSubmit)
        edit("Ask @jun")
        XCTAssertEqual(model.token?.query, "jun")
        model.edit("Ask @jun", selection: NSRange(location: 3, length: 0))
        XCTAssertNil(model.token, "the caret left the word")
        edit("/he"); XCTAssertEqual(model.command, "/h"); XCTAssertEqual(model.token?.marker, "/")
        edit("//he"); XCTAssertEqual(model.command, "//")
        edit("!ls"); XCTAssertEqual(model.command, "!l")
        edit(""); XCTAssertTrue(model.isEmpty && !model.hasWords && model.command.isEmpty && model.token == nil && !model.canSubmit)
        chat.stop(); await harness.close()
    }

    func testRowsAreTheSameOnlyWithTheSameContent() {
        var row = ChatRow(id: "a", role: "assistant", body: "Hello")
        let shown = TranscriptItem.message(row)
        XCTAssertTrue(shown.drawsLike(.message(row)))
        XCTAssertFalse(shown.drawsLike(.think(row)))
        row.body += "."
        XCTAssertFalse(shown.drawsLike(.message(row)))
        row.body = "Hello"
        row.reactions = [ChatReaction(emoji: "👍", count: 1)]
        XCTAssertFalse(shown.drawsLike(.message(row)))
        row.reactions = []; row.delivery = "failed"
        XCTAssertFalse(shown.drawsLike(.message(row)))
        // Every kind of row shows a changed body, and stays put with the same one.
        let exchange = ChatRowCrewExchange(id: "crew")
        let kinds: [(ChatRow) -> TranscriptItem] = [
            { .message($0) }, { .tool($0) }, { .think($0) }, { .diff($0) }, { .notice($0) }, { .routine($0) }, { .childNotification($0, []) },
            { .toolGroup([$0], subagent: false) }, { .background([$0]) }, { .crewExchange(exchange, [$0]) },
        ]
        var changed = row
        changed.body = "Changed"
        for kind in kinds {
            XCTAssertTrue(kind(row).drawsLike(kind(row)), kind(row).kindName)
            XCTAssertFalse(kind(row).drawsLike(kind(changed)), kind(row).kindName)
        }
        XCTAssertFalse(TranscriptItem.toolGroup([row], subagent: false).drawsLike(.toolGroup([row, row], subagent: false)))
        XCTAssertFalse(TranscriptItem.toolGroup([row], subagent: false).drawsLike(.toolGroup([row], subagent: true)))
    }

    func testMentionsRespectCaretAndUTF16() {
        let text = "Hello 👋 @src/file trailing"
        let caret = ("Hello 👋 @src/fi" as NSString).length
        let token = composerToken(text, caret: caret)
        XCTAssertEqual(token?.query, "src/fi")
        XCTAssertEqual(token?.range.location, ("Hello 👋 " as NSString).length)
        XCTAssertNil(composerToken("hello /help", caret: 11))
        XCTAssertEqual(composerToken("/help", caret: 3)?.query, "he")
    }

    func testLargePhotoKeepsProviderSizeWithinTheImageLimit() throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 4032, height: 3024), format: format).image { context in
            for column in 0..<8 {
                UIColor(hue: CGFloat(column) / 8, saturation: 0.7, brightness: 0.9, alpha: 1).setFill()
                context.fill(CGRect(x: column * 504, y: 0, width: 504, height: 3024))
            }
        }
        let bytes = try XCTUnwrap(composerImage(photo))
        XCTAssertEqual(Array(bytes.prefix(2)), [0xff, 0xd8])
        XCTAssertLessThanOrEqual(bytes.count, ComposerModel.maxImageBytes)
        let decoded = try XCTUnwrap(UIImage(data: bytes))
        XCTAssertEqual(max(decoded.size.width, decoded.size.height), 2048, accuracy: 1)
        let small = try XCTUnwrap(composerImage(photo, maxBytes: 32 * 1024))
        XCTAssertLessThanOrEqual(small.count, 32 * 1024)
    }

    func testSendFlushesLatestDraftOnceAndPreventsDoubleTap() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.composer != nil }
        let model = chat.input
        model.adopt(chat.composer)
        model.edit("First", selection: NSRange(location: 5, length: 0))
        model.edit("Latest 👋", selection: NSRange(location: 9, length: 0))
        model.submit(); model.submit()
        // `busy` drops before the composer's last refresh clears the text (the send's pending
        // receipt already blocks another tap), so wait for the cleared composer itself.
        try await waitUntil("send finished and composer cleared") { !model.busy && model.text.isEmpty }
        let drafts = harness.core.events.all.compactMap { if case .draft_set(let value) = $0 { return value }; return nil }
        let sends = harness.core.events.all.compactMap { if case .send(let value) = $0 { return value }; return nil }
        XCTAssertEqual(drafts.map(\.text), ["Latest 👋"])
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(sends.first?.draft_revision, drafts.first?.intent_id)
        XCTAssertEqual(model.text, "")
        XCTAssertFalse(model.canSubmit)
        chat.stop(); await harness.close()
    }

    func testRejectedDraftPreservesTextAndDoesNotSendOrKillHost() async throws {
        let harness = ChatHarness()
        try await harness.launch { $0.rejectDraft = true }
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.composer != nil }
        let model = chat.input; model.adopt(chat.composer)
        model.edit("Keep this", selection: NSRange(location: 9, length: 0))
        model.submit()
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.text, "Keep this")
        XCTAssertNotNil(model.notice)
        XCTAssertEqual(harness.core.events.count { if case .send = $0 { return true }; return false }, 0)
        XCTAssertFalse(chat.fatal)
        chat.stop(); await harness.close()
    }

    /// The first spoken message has no answer yet (a slow or lost connection) when the user speaks again.
    func testASecondSpokenMessageWaitsForTheFirstAndIsSentOnce() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.input.view != nil && chat.thread != nil }
        let model = chat.input
        func drafts() -> [String] { harness.core.events.all.compactMap { if case .draft_set(let value) = $0 { return value.text }; return nil } }
        func sends() -> Int { harness.core.events.count { if case .send = $0 { return true }; return false } }
        model.ask("First", voice: true)
        try await waitUntil("first send") { sends() == 1 && !model.busy && model.pending }
        model.ask("Second", voice: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(sends(), 1)
        harness.deliver { $0.completeSend() }
        try await waitUntil("second send") { sends() == 2 && !model.busy }
        harness.deliver { $0.completeSend() }
        try await waitUntil("settled") { !model.pending }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(drafts(), ["First", "Second"])
        XCTAssertEqual(sends(), 2)
        chat.stop(); await harness.close()
    }

    // MARK: Ask agent hand-off (file/diff viewer selections)

    func testAskAppendsToAnUnsentDraftWithoutSending() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.input.view != nil && chat.thread != nil }
        let model = chat.input
        model.edit("Keep this note", selection: NSRange(location: 14, length: 0))
        model.ask("Explain these lines")
        let expected = "Keep this note\n\nExplain these lines"
        try await waitUntil("draft") {
            harness.core.events.all.compactMap { if case .draft_set(let value) = $0 { return value.text }; return nil }.last == expected
        }
        XCTAssertEqual(model.text, expected)
        XCTAssertEqual(harness.core.events.count { if case .send = $0 { return true }; return false }, 0)
        chat.stop(); await harness.close()
    }
}

final class ComposerVerticalBudgetTests: XCTestCase {
    func testSuggestionsReserveLargeTypeActionsAndSteerHint() {
        for available: CGFloat in [340, 400, 450, 600] {
            let plan = composerVerticalPlan(available: available, controls: 92, hint: 60,
                                            minimumField: 102, suggestions: true)
            XCTAssertGreaterThanOrEqual(plan.field, 44)
            XCTAssertLessThanOrEqual(plan.field + plan.suggestions + 92 + 60 + 96, available)
            XCTAssertLessThanOrEqual(plan.suggestions, 198)
        }
    }
}
