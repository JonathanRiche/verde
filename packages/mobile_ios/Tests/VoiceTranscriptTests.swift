import XCTest
@testable import VerdeApp

/// What the user said to a companion stays until the host took it, and goes out once: first
/// messages from before the chat existed and the text of a Live call. A second message while the first
/// is still going out is in `ComposerTests`.
@MainActor
final class VoiceTranscriptTests: XCTestCase {
    private var harness: ChatHarness!

    override func setUp() async throws {
        try await super.setUp()
        harness = ChatHarness()
    }

    override func tearDown() async throws {
        await harness.close()
        harness = nil
        CompanionModel.makeRPC = CompanionModel.liveRPC
        try await super.tearDown()
    }

    private var drafts: [String] {
        harness.core.events.all.compactMap { if case .draft_set(let value) = $0 { return value.text }; return nil }
    }
    private var sends: Int { harness.core.events.count { if case .send = $0 { return true }; return false } }
    private var saves: [EventCompanionTranscriptSave] {
        harness.core.events.all.compactMap { if case .companion_transcript_save(let value) = $0 { return value }; return nil }
    }

    private func openChat() async throws -> TranscriptModel {
        try await harness.launch()
        let chat = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread)
        chat.start(); chat.setVisible(true)
        try await waitUntil("chat loaded") { chat.input.view != nil && chat.thread != nil }
        return chat
    }

    // MARK: Spoken messages

    func testWordsHeardWhenTheScreenClosedBecomeADraft() async throws {
        let chat = try await openChat()
        chat.input.ask("Check the build", send: false)
        try await waitUntil("draft saved") { self.drafts == ["Check the build"] }
        XCTAssertEqual(chat.input.text, "Check the build")
        XCTAssertEqual(sends, 0)
        chat.stop()
    }

    // MARK: Before the chat exists

    func testARefusedFirstMessageStaysAndALaterTranscriptJoinsIt() async throws {
        let voice = CompanionVoice()
        voice.hold("Check the build")
        XCTAssertEqual(voice.takeHeld(into: "juniper"), "Check the build")
        XCTAssertNil(voice.pendingPrompt)
        await voice.sendStarter("juniper", prompt: "Check the build", spoken: true) {
            // Still on its way: something else said meanwhile waits its turn, and a second tap does nothing.
            voice.hold("and the tests")
            XCTAssertNil(voice.takeHeld(into: "juniper"))
            XCTAssertEqual(voice.pendingPrompt, "and the tests")
            await voice.sendStarter("juniper", prompt: "Check the build", spoken: true) { XCTFail("sent twice"); return true }
            return false
        }
        XCTAssertEqual(voice.starters["juniper"], StarterDraft(text: "Check the build", prompt: nil, spoken: true))
        XCTAssertNotNil(voice.notice)
        XCTAssertNil(voice.takeHeld(into: "juniper"), "it joins an unsent draft instead of going out")
        XCTAssertEqual(voice.starters["juniper"]?.text, "Check the build\n\nand the tests")
        XCTAssertNil(voice.pendingPrompt)
        XCTAssertNil(voice.starters["moss"], "another companion never gets it")
    }

    func testAnAcceptedFirstMessageWaitsForItsChatAndIsTakenOnce() async throws {
        let voice = CompanionVoice()
        await voice.sendStarter("juniper", prompt: "Check the build", spoken: true) { true }
        XCTAssertEqual(voice.starters["juniper"], StarterDraft(text: "Check the build", prompt: "Check the build", spoken: true))
        // The chat appears while the answer is still on its way, and takes the message.
        await voice.sendStarter("moss", prompt: "Hello", spoken: false) {
            XCTAssertEqual(voice.starters.removeValue(forKey: "moss")?.prompt, "Hello")
            return false
        }
        XCTAssertNil(voice.starters["moss"], "nothing is left to send again")
    }

    func testTranscriptsHeldForAScreenNeverReplaceEachOther() {
        let voice = CompanionVoice()
        voice.hold("First")
        voice.hold("Second")
        XCTAssertEqual(voice.pendingPrompt, "First\n\nSecond")
    }

    // MARK: The text of a Live call

    private func endedCall() -> LiveTranscript {
        var record = LiveTranscript(sessionID: "call-1", companionName: "Juniper", providerLabel: "xAI Grok")
        record.user("Check the build", final: true, cumulative: true, at: 1)
        record.finish()
        return record
    }

    private func makeLive(_ rpc: FakeCompanionRPC) async throws -> LiveVoice {
        CompanionModel.makeRPC = { _, _ in rpc }
        try await harness.launch()
        let live = LiveVoice(companion: CompanionModel(browse: harness.browse), speech: CompanionVoice())
        live.saveRetry = .milliseconds(20)
        return live
    }

    private func list(_ revision: Int, active: String, juniper: String) -> FakeCompanionRPC.Reply {
        .ok(#"{"revision":\#(revision),"active_id":"\#(active)","companions":[{"id":"juniper","name":"Juniper","workspace_id":"home","thread_id":"\#(juniper)"},{"id":"moss","name":"Moss","workspace_id":"home","thread_id":"t-moss","sort_index":1}]}"#)
    }

    /// The call ended before its companion had a conversation, and another companion is active by now.
    func testAnEndedCallIsSavedOnceItsOwnCompanionHasAConversation() async throws {
        let rpc = FakeCompanionRPC()
        rpc.replies[.list] = [list(1, active: "moss", juniper: ""), list(2, active: "moss", juniper: ""), list(3, active: "moss", juniper: "t-juniper")]
        let live = try await makeLive(rpc)
        live.keep(endedCall(), host: harness.browse.hostID, companion: "juniper")
        try await waitUntil("saved") { !self.saves.isEmpty }
        XCTAssertEqual(rpc.count(.list), 3)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(saves.map(\.thread_id), ["t-juniper"], "once, and never into Moss's chat")
        XCTAssertEqual(saves.first?.messages.last?.body, "Check the build")
    }

    func testARefusedSaveIsTriedAgainWithTheSameKeys() async throws {
        let rpc = FakeCompanionRPC()
        rpc.replies[.list] = [list(1, active: "juniper", juniper: "t-juniper")]
        let live = try await makeLive(rpc)
        harness.core.refuseSaves = 1
        live.keep(endedCall(), host: harness.browse.hostID, companion: "juniper")
        try await waitUntil("second try") { self.saves.count == 2 }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(saves.count, 2, "nothing is sent after it was stored")
        XCTAssertEqual(saves[0].messages.map(\.key), saves[1].messages.map(\.key))
    }
}
