import SwiftUI
import XCTest
@testable import VerdeApp

/// A model, effort or speed picked in a companion's composer is also saved as the companion's brain.
/// When that save fails the composer says so and shows what is saved, not the refused choice. Runs
/// the companion screen itself; Android's `CompanionBrainSaveTest` covers the same cases.
@MainActor
final class CompanionBrainSaveTests: XCTestCase {
    /// A computer with one companion on the chat fixture's thread. `answer` refuses an update with an
    /// error, or nil saves it.
    private final class BrainRPC: CompanionRPC {
        var answer: ([String: Any]) -> CompanionRPCError? = { _ in nil }
        /// Updates wait while this is set.
        var hold = false
        private(set) var updates: [[String: Any]] = []
        private var revision = 1
        private var saved = ["model": "gpt-6-sol", "effort": "medium", "speed": "off"]
        private var row: String {
            """
            {"id":"juniper","name":"Juniper","provider":"codex","model":"\(saved["model"]!)","effort":"\(saved["effort"]!)",
             "speed":"\(saved["speed"]!)","workspace_id":"\(chatWS)","thread_id":"\(chatThread)","sort_index":1}
            """
        }

        func call(_ method: CompanionMethod, params: Data) async throws -> Data {
            switch method {
            case .list: return Data(#"{"revision":\#(revision),"active_id":"juniper","companions":[\#(row)]}"#.utf8)
            case .linksList: return Data(#"{"links":[]}"#.utf8)
            case .update:
                let sent = (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]
                updates.append(sent)
                while hold { try await Task.sleep(for: .milliseconds(10)) }
                if let error = answer(sent) { throw error }
                for key in saved.keys { if let value = sent[key] as? String { saved[key] = value } }
                revision += 1
                return Data(#"{"revision":\#(revision),"companion":\#(row)}"#.utf8)
            default: throw CompanionRPCError.remote(code: "unscripted")
            }
        }
    }

    private var harness: ChatHarness!
    private var rpc: BrainRPC!
    private var window: UIWindow!
    private var input: ComposerModel!

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        input = nil
        await harness?.close()
        harness = nil
        CompanionModel.makeRPC = CompanionModel.liveRPC
        try await super.tearDown()
    }

    private func openCompanion() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let rpc = BrainRPC()
        self.rpc = rpc
        CompanionModel.makeRPC = { _, _ in rpc }
        harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        await companion.refresh()
        let voice = CompanionVoice(), surface = CompanionSurfaceState()
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: CompanionSheet(
            model: companion, browse: harness.browse, voice: voice, live: LiveVoice(companion: companion, speech: voice),
            pill: LivePillState(), open: { _ in }, showHome: {}, onHosts: {}, surface: surface))
        window.makeKeyAndVisible()
        // The first companion screen in a test process is slow to appear on a busy Mac (as in
        // CompanionNavigationTests), so this allows as long as the tests there do.
        let opened = Date()
        try await waitUntil("composer", timeout: 30) {
            surface.cachedConversation(hostID: "alpha", workspace: chatWS, thread: chatThread)?.input.view != nil
        }
        print(String(format: "companion brain: composer after %.1f s", Date().timeIntervalSince(opened)))
        input = try XCTUnwrap(surface.cachedConversation(hostID: "alpha", workspace: chatWS, thread: chatThread)?.input)
        try await settle()
    }

    /// Lets the screen, and everything a save could still trigger, catch up: half a second in which the
    /// app kept responding. Time it spent busy (drawing its first screen, say) doesn't count.
    private func settle() async throws {
        let deadline = Date().addingTimeInterval(30)
        var responsive = 0
        while responsive < 50 {
            let asked = Date()
            guard asked < deadline else { return XCTFail("deadline: the app never kept responding for half a second") }
            try await Task.sleep(for: .milliseconds(10))
            responsive = Date().timeIntervalSince(asked) < 0.1 ? responsive + 1 : 0
        }
    }

    private func assertRefused(_ error: CompanionRPCError, says text: String) async throws {
        try await openCompanion()
        rpc.answer = { _ in error }
        input.select(.effort, "high")
        try await waitUntil("refusal", timeout: 10) { self.rpc.updates.count == 1 }
        try await waitUntil("notice", timeout: 10) { self.input.notice != nil }
        try await settle()
        XCTAssertEqual(input.displayedSelection?.effort, "medium", "the composer shows the saved effort")
        XCTAssertEqual(input.displayedSelection?.model, "gpt-6-sol")
        XCTAssertEqual(input.notice, text)
        XCTAssertEqual(rpc.updates.count, 1, "nothing is sent again by itself")
    }

    func testAChoiceTheComputerRefusesIsNotShownAsSaved() async throws {
        try await assertRefused(.remote(code: "invalid_params"), says: "The computer didn't accept that change, so it wasn't saved.")
    }

    func testAChoiceMadeWithoutAConnectionIsNotShownAsSaved() async throws {
        try await assertRefused(.remote(code: "offline"), says: "Couldn't reach the computer, so that change wasn't saved.")
    }

    func testAConnectionLostWhileSavingIsReported() async throws {
        try await assertRefused(.remote(code: "network"), says: "Lost the connection while saving. Check the setting and try again.")
    }

    func testASavedChoiceStaysWithoutANotice() async throws {
        try await openCompanion()
        input.select(.effort, "high")
        try await waitUntil("save", timeout: 10) { self.rpc.updates.count == 1 }
        try await settle()
        XCTAssertEqual(input.displayedSelection?.effort, "high")
        XCTAssertNil(input.notice)
    }

    /// The chat has no effort of its own, so its composer shows Auto while the companion has "medium"
    /// saved. Picking Auto there must still save it.
    func testAutoPickedWhileAutoIsShownIsSaved() async throws {
        try await openCompanion()
        XCTAssertNil(input.displayedSelection?.effort)
        input.select(.effort, "")
        try await waitUntil("save", timeout: 10) { self.rpc.updates.count == 1 }
        try await settle()
        XCTAssertEqual(rpc.updates.first?["effort"] as? String, "")
        XCTAssertEqual(rpc.updates.count, 1)
        XCTAssertNil(input.notice)
    }

    func testAnOlderRefusalDoesNotUndoANewerChoice() async throws {
        try await openCompanion()
        rpc.hold = true
        rpc.answer = { $0["effort"] as? String == "low" ? .remote(code: "invalid_params") : nil }
        input.select(.effort, "low")
        try await waitUntil("first save", timeout: 10) { self.rpc.updates.count == 1 }
        input.select(.effort, "high")
        try await settle()
        rpc.hold = false
        try await waitUntil("second save", timeout: 10) { self.rpc.updates.count == 2 }
        try await settle()
        XCTAssertEqual(input.displayedSelection?.effort, "high")
        XCTAssertNil(input.notice)
    }
}
