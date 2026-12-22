import SwiftUI
import UIKit
import XCTest
@testable import VerdeApp

/// The companion is a full-size destination in the content stack at every width (no sheet, no
/// side pane): every entry opens it there, Back returns to where the user was, and its draft,
/// transcript and tabs survive resizes and reopening. Also the chat list's devices menu label.
@MainActor
final class CompanionNavigationTests: XCTestCase {
    /// A daemon that lists Juniper by default and supports creating and switching companions.
    private final class OneCompanionRPC: CompanionRPC {
        private var revision: Int64 = 3
        private var activeID = "juniper"
        private var companions: [[String: Any]] = [
            ["id": "juniper", "name": "Juniper", "look": "moss", "workspace_id": chatWS, "thread_id": chatThread, "sort_index": 1],
        ]
        var createdNames: [String] = []

        func call(_ method: CompanionMethod, params: Data) async throws -> Data {
            switch method {
            case .list:
                return try JSONSerialization.data(withJSONObject: [
                    "revision": revision,
                    "active_id": activeID,
                    "companions": companions,
                ])
            case .create:
                let obj = (try? JSONSerialization.jsonObject(with: params) as? [String: Any]) ?? [:]
                let name = (obj["name"] as? String) ?? "Nova"
                let id = "cmp_\(name.lowercased())"
                createdNames.append(name)
                revision += 1
                let row: [String: Any] = [
                    "id": id, "name": name, "look": (obj["look"] as? String) ?? "cubby",
                    "workspace_id": chatWS, "thread_id": "th_\(id)", "sort_index": companions.count + 1,
                ]
                companions.append(row)
                return try JSONSerialization.data(withJSONObject: ["revision": revision, "companion": row])
            case .setActive:
                let obj = (try? JSONSerialization.jsonObject(with: params) as? [String: Any]) ?? [:]
                if let id = obj["id"] as? String { activeID = id }
                revision += 1
                return try JSONSerialization.data(withJSONObject: ["revision": revision, "active_id": activeID])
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
    private var harness: ChatHarness?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        await harness?.close()
        harness = nil
        UserDefaults.standard.removeObject(forKey: "layout.sidebar.collapsed")
        _ = PushInbox.shared.take()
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

    private func launch(width: CGFloat, rpc: OneCompanionRPC = OneCompanionRPC()) async throws -> Shell {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        CompanionModel.makeRPC = { _, _ in rpc }
        let harness = ChatHarness()
        self.harness = harness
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

    /// Observe the screen's model without creating one before SwiftUI presents the destination.
    private func conversation(_ shell: Shell) -> TranscriptModel? {
        shell.navigation.companionSurface.cachedConversation(hostID: companionRoute.host, workspace: chatWS, thread: chatThread)
    }

    private func openLoadedConversation(_ shell: Shell) async throws -> TranscriptModel {
        // SwiftUI can drop a push made while the launch stack is still moving.
        try await settle(shell, "launched")
        shell.navigation.openCompanion(host: companionRoute.host)
        try await waitUntil("Juniper pushed", timeout: 10) {
            shell.navigation.path == [self.companionRoute] && self.stackSettled(shell)
        }
        // ChatCore only publishes the thread and composer after the screen's onAppear sends focus.
        // Give navigation and the subsequent asynchronous decode separate bounded waits.
        try await waitUntil("Juniper presented and focused", timeout: 10) {
            self.conversation(shell) != nil && shell.harness.core.ensured
        }
        let model = try XCTUnwrap(conversation(shell))
        try await waitUntil("Juniper transcript and composer loaded", timeout: 10) {
            model.thread?.rows.isEmpty == false && model.input.view != nil
        }
        // waitUntil records a failure but returns on timeout. Never proceed with an unloaded model.
        _ = try XCTUnwrap(model.thread?.rows.first)
        _ = try XCTUnwrap(model.input.view)
        return model
    }

    /// Nothing is presented over the root: the companion is in the stack, not a sheet.
    private func assertNoSheet(_ shell: Shell, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(shell.window.rootViewController?.presentedViewController, message, file: file, line: line)
    }

    /// UIKit's navigation controllers under `controller`, including presented ones.
    private func navigationControllers(in controller: UIViewController?) -> [UINavigationController] {
        guard let controller else { return [] }
        var found = (controller as? UINavigationController).map { [$0] } ?? []
        for child in controller.children { found += navigationControllers(in: child) }
        return found + navigationControllers(in: controller.presentedViewController)
    }

    /// The content stack shows one screen per route over its root and no push or pop is running.
    /// SwiftUI may drop a path change made while the stack is still moving, so each step waits for
    /// this instead of sleeping for an animation's length.
    private func stackSettled(_ shell: Shell) -> Bool {
        let stacks = navigationControllers(in: shell.window.rootViewController)
        guard let content = stacks.max(by: { $0.viewControllers.count < $1.viewControllers.count }) else { return false }
        return stacks.allSatisfy { $0.transitionCoordinator == nil } && content.viewControllers.count == shell.navigation.path.count + 1
    }

    private func settle(_ shell: Shell, _ message: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil(message, timeout: 10, file: file, line: line) { self.stackSettled(shell) }
    }

    func testEveryEntryOpensTheFullSizeCompanionOnPhone() async throws {
        try await checkEveryEntryOpensTheFullSizeCompanion(width: 390)
    }

    func testEveryEntryOpensTheFullSizeCompanionBesideTheList() async throws {
        try await checkEveryEntryOpensTheFullSizeCompanion(width: 1024)
    }

    /// One width per test: each launches the whole root view and makes about a dozen moves.
    private func checkEveryEntryOpensTheFullSizeCompanion(width: CGFloat) async throws {
        let notification = PushTarget(hostID: "alpha", workspaceID: chatWS, threadID: chatThread, turnID: nil,
                                      kind: "turn_completed", action: .open, companionID: "juniper")
        let shell = try await launch(width: width)
        try await settle(shell, "launched at \(width)")
        // The header avatar / Companions row (the launcher's open) over an open chat.
        shell.navigation.path = [chat]
        try await settle(shell, "chat open at \(width)")
        shell.navigation.openCompanion(host: "alpha")
        XCTAssertEqual(shell.navigation.path, [chat, companionRoute])
        try await settle(shell, "companion pushed at \(width)")
        assertNoSheet(shell, "header entry at \(width)")
        XCTAssertEqual(shell.navigation.path, [chat, companionRoute], "the stack keeps the companion over the chat")
        // Back returns to the chat.
        shell.navigation.path.removeLast()
        try await settle(shell, "back to the chat at \(width)")
        XCTAssertEqual(shell.navigation.path, [chat])

        // A notification tap shown as the companion (warm start: a chat is open) replaces the detail so Back returns to the list.
        PushInbox.shared.open(notification)
        try await waitUntil("notification opens the companion at \(width)", timeout: 10) {
            shell.navigation.path == [self.companionRoute] && self.stackSettled(shell)
        }
        assertNoSheet(shell, "notification at \(width)")

        // Cold start: nothing open, the tap lands on the companion with the list under it.
        shell.navigation.path = []
        try await settle(shell, "list at \(width)")
        PushInbox.shared.open(notification)
        try await waitUntil("cold notification at \(width)", timeout: 10) {
            shell.navigation.path == [self.companionRoute] && self.stackSettled(shell)
        }
        assertNoSheet(shell, "cold notification at \(width)")

        // A notification for the companion's own thread (no companionID) also opens the companion screen.
        shell.navigation.path = []
        try await settle(shell, "list again at \(width)")
        PushInbox.shared.open(PushTarget(hostID: "alpha", workspaceID: chatWS, threadID: chatThread, turnID: nil,
                                         kind: "turn_completed", action: .open, companionID: nil))
        try await waitUntil("companion-thread notification at \(width)", timeout: 10) {
            shell.navigation.path == [self.companionRoute] && self.stackSettled(shell)
        }
        assertNoSheet(shell, "companion-thread notification at \(width)")
    }

    func testDraftTranscriptAndTabsSurviveSizeClassChanges() async throws {
        let shell = try await launch(width: 1024)
        let model = try await openLoadedConversation(shell)
        model.input.edit("Half-written thought", selection: NSRange(location: 20, length: 0))
        shell.navigation.companionSurface.tabs["juniper"] = .memory
        let rows = try XCTUnwrap(model.thread).rows.map(\.id)

        // Beside the list → one stack → beside the list again (an iPad split or a rotated phone).
        for width: CGFloat in [390, 700, 1024] {
            shell.window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(shell.navigation.path, [companionRoute], "the route stays at \(width)")
            assertNoSheet(shell, "width \(width)")
            XCTAssertTrue(conversation(shell) === model, "the same conversation at \(width)")
            XCTAssertEqual(model.input.text, "Half-written thought", "the draft at \(width)")
            XCTAssertEqual(model.thread?.rows.map(\.id), rows, "the transcript at \(width)")
        }

        // Closed and opened again: the same surface (tabs, draft, reading position).
        shell.navigation.path = []
        try await Task.sleep(for: .milliseconds(300))
        shell.navigation.openCompanion(host: "alpha")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(shell.navigation.companionSurface.tabs["juniper"], .memory)
        XCTAssertTrue(conversation(shell) === model)
        XCTAssertEqual(model.input.text, "Half-written thought")
    }

    func testNewCompanionCreateOpensNewCompanionWhileCancelPreservesJuniperAndDraft() async throws {
        let rpc = OneCompanionRPC()
        let shell = try await launch(width: 1024, rpc: rpc)
        let model = try await openLoadedConversation(shell)
        model.input.edit("Draft for Juniper", selection: NSRange(location: 0, length: 5))

        // Cancelling creation (never calling create) leaves Juniper active and its draft + selection untouched.
        XCTAssertEqual(shell.companion.active?.name, "Juniper")
        XCTAssertTrue(rpc.createdNames.isEmpty)
        XCTAssertEqual(model.input.text, "Draft for Juniper")
        XCTAssertEqual(model.input.selection, NSRange(location: 0, length: 5))

        // Creating "Nova" creates and activates Nova so the full-size companion view switches to Nova.
        let error = await shell.companion.create(CompanionDraft(name: "Nova", provider: "codex", model: "gpt-5"))
        XCTAssertNil(error)
        XCTAssertEqual(rpc.createdNames, ["Nova"])
        XCTAssertEqual(shell.companion.active?.name, "Nova")
        XCTAssertEqual(shell.navigation.path, [companionRoute])
    }

    func testSidebarCollapsePreservesDraftSelectionAndScrollOnLargeAndPhoneLayouts() async throws {
        UserDefaults.standard.set(false, forKey: "layout.sidebar.collapsed")
        let shell = try await launch(width: 1024)
        let model = try await openLoadedConversation(shell)
        model.input.edit("Draft kept across sidebar toggle", selection: NSRange(location: 6, length: 4))
        shell.navigation.companionSurface.scroll.position = "anchor-row-1"
        shell.navigation.companionSurface.scroll.follow = false

        // Collapse sidebar on large layout: reclaims full width (no residual rail) and preserves draft, selection & scroll.
        UserDefaults.standard.set(true, forKey: "layout.sidebar.collapsed")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(AdaptivePanes(width: 1024, sidebarCollapsed: true).contentLeading, 0)
        XCTAssertTrue(conversation(shell) === model)
        XCTAssertEqual(model.input.text, "Draft kept across sidebar toggle")
        XCTAssertEqual(model.input.selection, NSRange(location: 6, length: 4))
        XCTAssertEqual(shell.navigation.companionSurface.scroll.position, "anchor-row-1")

        // Expand sidebar again: draft, selection, scroll and route stay intact.
        UserDefaults.standard.set(false, forKey: "layout.sidebar.collapsed")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(AdaptivePanes(width: 1024, sidebarCollapsed: false).contentLeading, AdaptivePanes.sidebarWidth)
        XCTAssertEqual(model.input.text, "Draft kept across sidebar toggle")
        XCTAssertEqual(model.input.selection, NSRange(location: 6, length: 4))
        XCTAssertEqual(shell.navigation.companionSurface.scroll.position, "anchor-row-1")

        // Narrow to phone width (390pt): docked sidebar disabled, draft and selection still preserved.
        shell.window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(AdaptivePanes(width: 390, sidebarCollapsed: false).tier.docked)
        XCTAssertEqual(model.input.text, "Draft kept across sidebar toggle")
        XCTAssertEqual(model.input.selection, NSRange(location: 6, length: 4))
    }
}
