import SwiftUI
import UIKit
import XCTest
@testable import VerdeApp

/// The companion is a full-size destination in the content stack at every width (no sheet, no
/// side pane): every entry opens it there, Back returns to where the user was, and its draft,
/// transcript and tabs survive resizes and reopening. Also the chat list's devices menu label.
@MainActor
final class CompanionNavigationTests: XCTestCase {
    /// A daemon that always lists one companion whose chat is the chat fixture's thread.
    private final class OneCompanionRPC: CompanionRPC {
        func call(_ method: CompanionMethod, params: Data) async throws -> Data {
            switch method {
            case .list:
                return Data("""
                {"revision":3,"active_id":"juniper","companions":[{"id":"juniper","name":"Juniper","look":"moss",
                 "workspace_id":"\(chatWS)","thread_id":"\(chatThread)","sort_index":1}]}
                """.utf8)
            case .linksList: return Data(#"{"links":[]}"#.utf8)
            default: throw CompanionRPCError.remote(code: "unscripted")
            }
        }
    }

    @MainActor private final class QuietPush: PushSystem {
        func authorization() async -> PushAuthorization { .denied }
        func requestAuthorization() async -> Bool { false }
        func registerForRemoteNotifications() {}
    }

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        CompanionModel.makeRPC = CompanionModel.liveRPC
        FocusClaim.owner = nil
        try await super.tearDown()
    }

    private let chat = HostRoute(host: "alpha", route: .thread(workspace: "fixture-ws", thread: "layout-thread"))
    private let companionRoute = HostRoute(host: "alpha", route: .companion)

    // MARK: Path rules

    func testOpeningPushesOverWhatIsOpenAndBackReturnsThere() {
        XCTAssertEqual(companionPath([], host: "alpha"), [companionRoute], "from the list: Back returns to the list")
        XCTAssertEqual(companionPath([chat], host: "alpha"), [chat, companionRoute], "over an open chat: Back returns to it")
        XCTAssertEqual(companionPath([chat, companionRoute], host: "alpha"), [chat, companionRoute], "already on top: nothing moves")
        let child = HostRoute(host: "alpha", route: .thread(workspace: "companions", thread: "crew-1"))
        XCTAssertEqual(companionPath([chat, companionRoute, child], host: "alpha"), [chat, companionRoute],
                       "under a chat it opened: back to it, not a second copy")

        let navigation = AppNavigation()
        navigation.path = [chat]
        navigation.openCompanion(host: "alpha")
        XCTAssertTrue(navigation.companionOnTop)
        navigation.path.removeLast()
        XCTAssertEqual(navigation.path, [chat], "Back restores the previous route")
    }

    func testDevicesMenuLabel() {
        XCTAssertEqual(deviceMenuTitle(nil), "All devices")
        XCTAssertEqual(deviceMenuAccessibility(nil), "Devices: All devices")
        XCTAssertEqual(deviceMenuTitle("SLS"), "SLS")
        XCTAssertEqual(deviceMenuAccessibility("SLS"), "Devices: SLS")
    }

    // MARK: The real root view

    private struct Shell {
        let harness: ChatHarness
        let navigation: AppNavigation
        let companion: CompanionModel
        let window: UIWindow
    }

    private func launch(width: CGFloat) async throws -> Shell {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        CompanionModel.makeRPC = { _, _ in OneCompanionRPC() }
        let harness = ChatHarness()
        try await harness.launch()
        let companion = CompanionModel(browse: harness.browse)
        let voice = CompanionVoice()
        let live = LiveVoice(companion: companion, speech: voice)
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())
        let navigation = AppNavigation()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
        window.rootViewController = UIHostingController(rootView: RootView(hosts: harness.hosts, browse: harness.browse, push: push,
                                                                           companion: companion, companionVoice: voice, live: live,
                                                                           navigation: navigation))
        window.makeKeyAndVisible()
        self.window = window
        try await waitUntil("companion roster", timeout: 10) { companion.active != nil }
        return Shell(harness: harness, navigation: navigation, companion: companion, window: window)
    }

    /// The companion conversation the full-size screen shows (made by the screen itself).
    private func conversation(_ shell: Shell) -> TranscriptModel {
        shell.navigation.companionSurface.conversation(browse: shell.harness.browse, workspace: chatWS, thread: chatThread)
    }

    /// Nothing is presented over the root: the companion is in the stack, not a sheet.
    private func assertNoSheet(_ shell: Shell, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(shell.window.rootViewController?.presentedViewController, message, file: file, line: line)
    }

    func testEveryEntryOpensTheFullSizeCompanionOnPhoneAndBesideTheList() async throws {
        for width: CGFloat in [390, 1024] {
            let shell = try await launch(width: width)
            // The header avatar / Companions row (the launcher's open) over an open chat.
            shell.navigation.path = [chat]
            try await Task.sleep(for: .milliseconds(300))
            shell.navigation.openCompanion(host: "alpha")
            try await waitUntil("companion on top at \(width)") { shell.navigation.companionOnTop }
            try await Task.sleep(for: .milliseconds(600))
            assertNoSheet(shell, "header entry at \(width)")
            XCTAssertEqual(shell.navigation.path, [chat, companionRoute])
            // Back returns to the chat.
            shell.navigation.path.removeLast()
            try await Task.sleep(for: .milliseconds(700))
            XCTAssertEqual(shell.navigation.path, [chat])

            // A notification tap shown as the companion (warm start: a chat is open) replaces the detail so Back returns to the list.
            PushInbox.shared.open(PushTarget(hostID: "alpha", workspaceID: chatWS, threadID: chatThread, turnID: nil,
                                             kind: "turn_completed", action: .open, companionID: "juniper"))
            try await waitUntil("notification opens the companion at \(width)") { shell.navigation.path == [self.companionRoute] }
            try await Task.sleep(for: .milliseconds(600))
            assertNoSheet(shell, "notification at \(width)")
            XCTAssertEqual(shell.navigation.path, [companionRoute], "Notification replaces detail so Back returns to the list")

            // Cold start: nothing open, the tap lands on the companion with the list under it.
            shell.navigation.path = []
            try await Task.sleep(for: .milliseconds(700))
            PushInbox.shared.open(PushTarget(hostID: "alpha", workspaceID: chatWS, threadID: chatThread, turnID: nil,
                                             kind: "turn_completed", action: .open, companionID: "juniper"))
            try await waitUntil("cold notification at \(width)") { shell.navigation.path == [self.companionRoute] }
            try await Task.sleep(for: .milliseconds(600))
            assertNoSheet(shell, "cold notification at \(width)")

            // A notification for the companion's own thread (no companionID) also opens the companion screen.
            shell.navigation.path = []
            try await Task.sleep(for: .milliseconds(700))
            PushInbox.shared.open(PushTarget(hostID: "alpha", workspaceID: chatWS, threadID: chatThread, turnID: nil,
                                             kind: "turn_completed", action: .open, companionID: nil))
            try await waitUntil("companion-thread notification at \(width)") { shell.navigation.path == [self.companionRoute] }
            assertNoSheet(shell, "companion-thread notification at \(width)")

            shell.window.isHidden = true
            await shell.harness.close()
        }
    }

    func testDraftTranscriptAndTabsSurviveSizeClassChanges() async throws {
        let shell = try await launch(width: 1024)
        shell.navigation.openCompanion(host: "alpha")
        let model = conversation(shell)
        try await waitUntil("transcript loaded") { model.thread != nil && model.input.view != nil }
        model.input.edit("Half-written thought", selection: NSRange(location: 20, length: 0))
        shell.navigation.companionSurface.tabs["juniper"] = .memory
        let rows = model.thread?.rows.count

        // Beside the list → one stack → beside the list again (an iPad split or a rotated phone).
        for width: CGFloat in [390, 700, 1024] {
            shell.window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(shell.navigation.path, [companionRoute], "the route stays at \(width)")
            assertNoSheet(shell, "width \(width)")
            XCTAssertTrue(conversation(shell) === model, "the same conversation at \(width)")
            XCTAssertEqual(model.input.text, "Half-written thought", "the draft at \(width)")
            XCTAssertEqual(model.thread?.rows.count, rows, "the transcript at \(width)")
        }

        // Closed and opened again: the same surface (tabs, draft, reading position).
        shell.navigation.path = []
        try await Task.sleep(for: .milliseconds(300))
        shell.navigation.openCompanion(host: "alpha")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(shell.navigation.companionSurface.tabs["juniper"], .memory)
        XCTAssertTrue(conversation(shell) === model)
        XCTAssertEqual(model.input.text, "Half-written thought")
        await shell.harness.close()
    }
}
