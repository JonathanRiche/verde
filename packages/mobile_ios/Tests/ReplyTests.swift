import XCTest
@testable import VerdeApp

/// Reply to a passage (`chat.reply_to.v1`): intents, the composer chip from the core projection,
/// the sent row's quote, capability gating and jump-to-source.
@MainActor
final class ReplyTests: XCTestCase {
    private func json(_ event: Event) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any]
        return try XCTUnwrap(object?["composer_reply"] as? [String: Any] ?? object)
    }

    func testSetAndClearPayloads() throws {
        let set = composerReplyEvent(intentID: "i1", workspaceID: "ws", threadID: "th",
                                           reply: ChatReply(message_id: "m7", quote: "Ship it on Friday.", author: "Codex"))
        guard case .composer_reply(let value) = set else { return XCTFail("not composer_reply") }
        XCTAssertEqual([value.intent_id, value.workspace_id, value.thread_id, value.message_id, value.quote, value.author],
                       ["i1", "ws", "th", "m7", "Ship it on Friday.", "Codex"])
        let clear = composerReplyEvent(intentID: "i2", workspaceID: "ws", threadID: "th", reply: nil)
        guard case .composer_reply(let cleared) = clear else { return XCTFail("not composer_reply") }
        XCTAssertEqual(cleared.message_id, "", "an empty message_id clears the reply")
        XCTAssertEqual(cleared.quote, "")
        XCTAssertEqual(cleared.author, "")
        // The wire form carries the same fields.
        let wire = try json(set)
        XCTAssertEqual(wire["message_id"] as? String, "m7")
        XCTAssertEqual(wire["quote"] as? String, "Ship it on Friday.")
    }

    func testChipComesFromTheProjectionAndCancelKeepsTheDraft() async throws {
        let harness = ChatHarness()
        try await harness.launch { $0.canReply = true }
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.input.view != nil }
        let model = chat.input
        XCTAssertTrue(model.canReply)
        XCTAssertNil(model.reply)
        model.edit("My answer", selection: NSRange(location: 9, length: 0))
        model.setReply(messageID: "m7", quote: "Ship it on Friday.", author: "Codex")
        try await waitUntil("reply chip") { model.reply != nil }
        XCTAssertEqual(model.reply?.message_id, "m7")
        XCTAssertEqual(model.reply?.author, "Codex")
        XCTAssertEqual(replyChipAccessibility(try XCTUnwrap(model.reply)), "Replying to Codex: Ship it on Friday.")
        model.cancelReply()
        try await waitUntil("reply cleared") { model.reply == nil }
        let replies = harness.core.events.all.compactMap { if case .composer_reply(let value) = $0 { return value }; return nil }
        XCTAssertEqual(replies.map(\.message_id), ["m7", ""])
        XCTAssertEqual(model.text, "My answer", "cancelling keeps the draft")
        chat.stop(); await harness.close()
    }

    func testSentQuoteComesFromThreadRows() async throws {
        var source = ChatRow(id: "a-source", role: "assistant", author: "Codex", body: "Ship it on Friday.")
        source.message_id = "m-source"
        var quoted = ChatRow(id: "u-quoted", role: "user", body: "Agreed")
        quoted.reply_to = ChatReplyTo(host_id: "rt-1", workspace_id: chatWS, thread_id: chatThread, message_id: "m-source", quote: "Ship it", author: "Codex")
        let harness = ChatHarness()
        try await harness.launch { $0.extraRows = [source, quoted] }
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil("rows") { chat.items.contains { if case .message(let row) = $0 { return row.id == "u-quoted" }; return false } }
        let rows = chat.items.compactMap { if case .message(let row) = $0 { return row }; return nil }
        XCTAssertEqual(rows.first { $0.id == "u-quoted" }?.reply_to?.message_id, "m-source")
        XCTAssertNil(rows.first { $0.id != "u-quoted" }?.reply_to, "rows without reply_to show no quote")
        // Jump to source: the quoted message is loaded here, an unknown one isn't.
        XCTAssertTrue(chat.reveal(messageID: "m-source"))
        XCTAssertEqual(chat.revealRequest?.itemID, "r:a-source")
        chat.revealHandled()
        XCTAssertFalse(chat.reveal(messageID: "m-not-loaded"))
        XCTAssertNil(chat.revealRequest)
        chat.stop(); await harness.close()
    }

    func testReplyIsHiddenWithoutTheCapability() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil { chat.input.view != nil }
        XCTAssertFalse(chat.input.canReply)
        chat.input.setReply(messageID: "m7", quote: "quote", author: "Codex")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(harness.core.events.count { if case .composer_reply = $0 { return true }; return false }, 0)
        chat.stop(); await harness.close()
    }

    func testReplyableGating() {
        let row = ChatRow(id: "1", role: "assistant", body: "Hello")
        XCTAssertTrue(replyable(row, text: "Hello", canReply: true))
        XCTAssertFalse(replyable(row, text: "Hello", canReply: false), "host lacks chat.reply_to.v1")
        XCTAssertFalse(replyable(row, text: "  \n", canReply: true), "nothing to quote")
        var pending = row; pending.delivery = "pending"
        XCTAssertFalse(replyable(pending, text: "Hello", canReply: true), "provisional rows have no stored id")
        var streaming = row; streaming.delivery = "streaming"
        XCTAssertFalse(replyable(streaming, text: "Hello", canReply: true))
    }

    func testSelectedQuote() {
        let text = "First line.\nSecond 👋 line."
        XCTAssertEqual(selectedQuote(text, range: NSRange(location: 0, length: 11)), "First line.")
        XCTAssertEqual(selectedQuote(text, range: (text as NSString).range(of: "Second 👋")), "Second 👋")
        XCTAssertNil(selectedQuote(text, range: NSRange(location: 3, length: 0)))
        XCTAssertNil(selectedQuote(text, range: NSRange(location: 11, length: 1)), "only a newline")
    }

    func testQuoteRenderingFromRows() {
        let plain = ChatRow(id: "u1", role: "user", body: "Sounds good")
        XCTAssertNil(plain.reply_to)
        var quoted = plain
        quoted.reply_to = ChatReplyTo(host_id: "rt-sls", workspace_id: "ws", thread_id: "th", message_id: "m7", quote: "Ship it", author: "Codex")
        let devices: [(runtimeID: String?, label: String)] = [(runtimeID: "rt-mac", label: "Mac"), (runtimeID: "rt-sls", label: "SLS")]
        let device = replyQuoteDevice(quoted.reply_to?.host_id, ownRuntimeID: "rt-mac", devices: devices)
        XCTAssertEqual(device, "SLS")
        XCTAssertEqual(replyQuoteHeader(author: "Codex", device: device), "Codex · SLS")
        XCTAssertNil(replyQuoteDevice("rt-mac", ownRuntimeID: "rt-mac", devices: devices), "the chat's own device isn't named")
        XCTAssertNil(replyQuoteDevice("rt-gone", ownRuntimeID: "rt-mac", devices: devices))
        XCTAssertNil(replyQuoteDevice(nil, ownRuntimeID: "rt-mac", devices: devices), "optimistic rows have no host id yet")
        XCTAssertEqual(replyQuoteHeader(author: "Codex", device: nil), "Codex")
        XCTAssertEqual(replyQuoteHeader(author: " ", device: nil), "Earlier message")
        // reply_to round-trips through the row's wire form (message list rows, so it shows after reopening).
        let decoded = try? JSONDecoder().decode(ChatRow.self, from: JSONEncoder().encode(quoted))
        XCTAssertEqual(decoded?.reply_to?.quote, "Ship it")
        XCTAssertEqual(decoded?.reply_to?.author, "Codex")
    }

    func testChipTitlesAndAccessibility() {
        XCTAssertEqual(replyChipTitle("Codex"), "Replying to Codex")
        XCTAssertEqual(replyChipTitle(""), "Replying to a message")
        let long = String(repeating: "a", count: 400)
        let spoken = replyChipAccessibility(ChatReply(message_id: "m", quote: long, author: "You"))
        XCTAssertTrue(spoken.hasPrefix("Replying to You: aaa"))
        XCTAssertTrue(spoken.hasSuffix("…"))
        XCTAssertEqual(spoken.count, "Replying to You: ".count + 301)
    }

    func testJumpToSourceFindsLoadedMessagesOnly() {
        var stored = ChatRow(id: "row-1", role: "assistant", body: "Ship it")
        stored.message_id = "m7"
        let items: [TranscriptItem] = [.message(ChatRow(id: "row-0", role: "user", body: "hi")), .message(stored)]
        XCTAssertEqual(transcriptItemID(forMessage: "m7", in: items), "r:row-1")
        XCTAssertEqual(transcriptItemID(forMessage: "row-0", in: items), "r:row-0")
        XCTAssertNil(transcriptItemID(forMessage: "m-older", in: items), "Earlier message not loaded")
    }
}
