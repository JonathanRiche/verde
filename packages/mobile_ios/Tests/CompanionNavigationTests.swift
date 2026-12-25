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
        private var companions: [[String: Any]]
        var createdNames: [String] = []

        /// `threadID` is Juniper's own chat; another one leaves the recorded chat an ordinary chat.
        init(threadID: String = chatThread) {
            companions = [["id": "juniper", "name": "Juniper", "look": "moss", "workspace_id": chatWS, "thread_id": threadID, "sort_index": 1]]
        }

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
    /// Each change of the stack seen while waiting, in seconds after launch, for a failure message.
    private var trace: [String] = []
    private var traceStart = Date()
    private var tracedState = ""
    private var tracedAt = Date()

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

    func testRemoteCrewChatReturnsToTheCompanionOnItsOriginalHost() {
        let far = HostRoute(host: "studio", route: .thread(workspace: "w", thread: "crew-1"))
        let target = HostRoute(host: "alpha", route: .companionTarget("juniper"))
        let navigation = AppNavigation()
        // Opened from either companion screen: back to that very screen, never a second copy.
        for screen in [companionRoute, target] {
            navigation.path = [chat, screen, far]
            navigation.returnToCompanion(host: "alpha", companionID: "juniper")
            XCTAssertEqual(navigation.path, [chat, screen])
        }
        // Opened from the list: the companion opens on its own host, over the chat.
        navigation.path = [far]
        navigation.returnToCompanion(host: "alpha", companionID: "juniper")
        XCTAssertEqual(navigation.path, [far, companionRoute])
        XCTAssertEqual(navigation.companionSurface.selectedTarget, CompanionIdentity(hostID: "alpha", companionID: "juniper"))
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
        let voice: CompanionVoice
        let window: UIWindow
    }

    private func launch(width: CGFloat, rpc: OneCompanionRPC = OneCompanionRPC(),
                        setup: @escaping (ChatCore) -> Void = { _ in }) async throws -> Shell {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        CompanionModel.makeRPC = { _, _ in rpc }
        let harness = ChatHarness()
        self.harness = harness
        try await harness.launch(setup: setup)
        let companion = CompanionModel(browse: harness.browse)
        let voice = CompanionVoice()
        let live = LiveVoice(companion: companion, speech: voice)
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())
        let navigation = AppNavigation()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
        window.rootViewController = UIHostingController(rootView: RootView(hosts: harness.hosts, browse: harness.browse, push: push,
                                                                           companion: companion, companionVoice: voice, live: live,
                                                                           navigation: navigation,
                                                                           lock: AppLock(storage: MemoryStorage())))
        window.makeKeyAndVisible()
        self.window = window
        traceStart = Date()
        tracedAt = traceStart
        let shell = Shell(harness: harness, navigation: navigation, companion: companion, voice: voice, window: window)
        // The first root-view launch in a full run can take well over 10 s to show the roster (the
        // roster arrives, just late); the screenshot tests allow 30 s for the same first launch.
        let roster = await poll(seconds: 30) { companion.active != nil }
        if !roster { XCTFail("deadline: companion roster; \(diagnosis(shell))") }
        return shell
    }

    /// Observe the screen's model without creating one before SwiftUI presents the destination.
    private func conversation(_ shell: Shell) -> TranscriptModel? {
        shell.navigation.companionSurface.cachedConversation(hostID: companionRoute.host, workspace: chatWS, thread: chatThread)
    }

    private func openLoadedConversation(_ shell: Shell) async throws -> TranscriptModel {
        // SwiftUI can drop a push made while the root view is still applying launch updates (the
        // roster arriving re-renders it), and the stack can look settled in between. Wait for it to
        // stay settled, and if the push is still dropped, go back to the list and push again.
        var pushed = false
        for _ in 0..<3 where !pushed {
            try await settleSteadily(shell)
            shell.navigation.openCompanion(host: companionRoute.host)
            pushed = await poll(seconds: 5) { shell.navigation.path == [self.companionRoute] && self.stackSettled(shell) }
            if !pushed {
                print("companion nav: push not shown after 5 s; \(diagnosis(shell))")
                await watchStack(shell, "push not shown after 5 s")
                shell.navigation.path = []
            }
        }
        // Stop here: the path was just emptied, so going on would report a route lost by the app.
        _ = try XCTUnwrap(pushed ? shell : nil, "Juniper pushed; \(diagnosis(shell))")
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
        record(shell, stacks)
        guard let content = stacks.max(by: { $0.viewControllers.count < $1.viewControllers.count }) else { return false }
        return stacks.allSatisfy { $0.transitionCoordinator == nil } && content.viewControllers.count == shell.navigation.path.count + 1
    }

    /// Notes the stack's state when it changed, and any second or more in which nothing could look at it.
    private func record(_ shell: Shell, _ stacks: [UINavigationController]) {
        let now = Date()
        let gap = now.timeIntervalSince(tracedAt)
        let screens = stacks.map { stack in "\(stack.viewControllers.count)" + (stack.transitionCoordinator == nil ? "" : "+moving") }
        let state = "path \(shell.navigation.path.count) stacks " + screens.joined(separator: ",")
        if state != tracedState || gap >= 1 {
            let late = gap >= 1 ? String(format: " (last looked %.1f s before)", gap) : ""
            trace.append(String(format: "%.1f s ", now.timeIntervalSince(traceStart)) + state + late)
        }
        tracedState = state
        tracedAt = now
    }

    /// With TEST_RUNNER_VERDE_NAV_TRACE set, leaves a stack that missed its deadline alone for up to a
    /// minute and prints whether it settles by itself (slow) or never does (stuck). Only for finding a
    /// cause: a slide left alone can also make the next try pass, so don't compare such runs' counts.
    private func watchStack(_ shell: Shell, _ message: String) async {
        guard ProcessInfo.processInfo.environment["VERDE_NAV_TRACE"] != nil else { return }
        let start = Date()
        let settled = await poll(seconds: 60) { self.stackSettled(shell) }
        let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
        print("companion nav: \(message), then \(settled ? "settled by itself" : "still not settled") after \(seconds) s more; \(diagnosis(shell))")
    }

    /// The top bar's items as UIKit holds them, its views, and what accessibility reports there: tells
    /// a button missing from the bar from one that is there but not in the accessibility tree.
    private func barDiagnosis(_ shell: Shell) -> String {
        let stacks = navigationControllers(in: shell.window.rootViewController)
        guard let stack = stacks.max(by: { $0.viewControllers.count < $1.viewControllers.count }) else { return "no stack" }
        func items(_ groups: [UIBarButtonItemGroup]) -> [String] {
            groups.flatMap { $0.barButtonItems }.map { item in
                let name = item.accessibilityLabel ?? item.title ?? "unnamed"
                let view = item.customView.map { "\($0.frame.integral)" } ?? "no custom view"
                return name + " " + view + (item.isHidden ? " hidden" : "")
            }
        }
        let item = stack.topViewController?.navigationItem
        var views: [String] = []
        func visit(_ view: UIView) {
            let frame = view.convert(view.bounds, to: shell.window).integral
            let name = String(describing: type(of: view)).prefix(40)
            views.append("\(name) \(frame)" + (view.isHidden ? " hidden" : "") + (view.alpha < 1 ? " alpha \(view.alpha)" : ""))
            view.subviews.forEach(visit)
        }
        visit(stack.navigationBar)
        var reported: [String] = []
        let bottom = shell.window.frame.minY + 120
        _ = element(in: shell.window) { node in
            if node.accessibilityFrame.midY < bottom {
                reported.append((node.accessibilityLabel ?? "unlabelled") + " \(node.accessibilityFrame.integral)")
            }
            return false
        }
        return "leading \(items(item?.leadingItemGroups ?? [])), trailing \(items(item?.trailingItemGroups ?? [])), "
            + "accessibility \(reported), bar views \(views.prefix(80))"
    }

    /// Keeps a picture of the test's own window. The test host's app-lock screen covers it, so a picture of
    /// the simulator doesn't show it. Goes with the test's results, and to VERDE_NAV_SHOTS when that is set.
    /// Without `afterScreenUpdates` it is what was last drawn, not a fresh drawing that could hide a glitch.
    private func saveScreen(_ shell: Shell, _ name: String, afterScreenUpdates: Bool) {
        let window = shell.window
        var drawn = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            drawn = window.drawHierarchy(in: window.bounds, afterScreenUpdates: afterScreenUpdates)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let file = "nav-\(name)-\(Int(Date().timeIntervalSince1970)).png"
        print("companion nav: picture \(file), \(drawn ? "complete" : "incomplete")")
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else { return }
        do {
            try image.pngData()?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
        } catch {
            print("companion nav: picture not saved: \(error)")
        }
    }

    /// What the stack, the scene's windows and the app-lock read look like, for a failure message.
    private func diagnosis(_ shell: Shell) -> String {
        let stacks = navigationControllers(in: shell.window.rootViewController)
            .map { "\($0.viewControllers.count)\($0.transitionCoordinator == nil ? "" : "+moving")\($0.transitionCoordinator?.isInteractive == true ? " interactive" : "")"
                + " top \($0.topViewController.map { String(describing: type(of: $0)).prefix(60) } ?? "none")" }
        let windows = (shell.window.windowScene?.windows ?? [])
            .map { "\(type(of: $0))@\($0.windowLevel.rawValue)\($0.isHidden ? " hidden" : "")\($0.isKeyWindow ? " key" : "")" }
        let lock: String
        do { lock = try KeychainStorage().get("ios/1/app-lock") == nil ? "none" : "saved" } catch { lock = "error \(error)" }
        return "path \(shell.navigation.path.count), stacks \(stacks), windows \(windows), lock read \(lock), "
            + "state \(UIApplication.shared.applicationState.rawValue), roster \(shell.companion.active != nil), "
            + "trace \(trace.suffix(40))"
    }

    /// Whether `condition` holds within `seconds`, without recording a failure.
    private func poll(seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// The stack stays settled for half a second (a moment between two updates is not enough).
    private func settleSteadily(_ shell: Shell, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(20)
        var since: Date?
        while Date() < deadline {
            if stackSettled(shell) {
                let start = since ?? Date()
                if Date().timeIntervalSince(start) >= 0.5 { return }
                since = start
            } else {
                since = nil
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("deadline: stack settled for 0.5 s; \(diagnosis(shell))", file: file, line: line)
        await watchStack(shell, "stack not settled within 20 s")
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

    /// A notification tapped while a push or pop is still sliding opens its screen once the slide ends,
    /// instead of being dropped (the route set but the stack never showing it, or the route lost).
    func testNotificationTappedDuringASlideStillOpensOnPhone() async throws {
        try await checkNotificationTappedDuringASlideStillOpens(width: 390)
    }

    func testNotificationTappedDuringASlideStillOpensBesideTheList() async throws {
        try await checkNotificationTappedDuringASlideStillOpens(width: 1024)
    }

    private func checkNotificationTappedDuringASlideStillOpens(width: CGFloat) async throws {
        let companionTap = PushTarget(hostID: "alpha", workspaceID: chatWS, threadID: chatThread, turnID: nil,
                                      kind: "turn_completed", action: .open, companionID: "juniper")
        let chatTap = PushTarget(hostID: "alpha", workspaceID: "fixture-ws", threadID: "layout-thread", turnID: nil,
                                 kind: "turn_completed", action: .open, companionID: nil)
        let shell = try await launch(width: width)
        try await settleSteadily(shell)

        // Tapped while a chat is sliding in: the companion replaces it.
        shell.navigation.path = [chat]
        // On a phone the chat slides in; beside the list it replaces the detail, so tap mid-update.
        if width < 700 { try await waitUntil("push sliding", timeout: 5) { self.sliding(shell) } }
        PushInbox.shared.open(companionTap)
        try await waitUntil("companion opens after the push", timeout: 10) {
            shell.navigation.path == [self.companionRoute] && self.stackSettled(shell)
        }
        try await settleSteadily(shell)
        assertNoSheet(shell, "tap during a push")

        // Tapped while Back is sliding the companion out: the chat opens.
        shell.navigation.path = []
        if width < 700 { try await waitUntil("pop sliding", timeout: 5) { self.sliding(shell) } }
        PushInbox.shared.open(chatTap)
        try await waitUntil("chat opens after the pop", timeout: 10) {
            shell.navigation.path == [self.chat] && self.stackSettled(shell)
        }
        try await settleSteadily(shell)
        XCTAssertEqual(shell.navigation.path, [chat], "the opened chat stays open")
    }

    /// A push or pop is running in one of the window's navigation stacks.
    private func sliding(_ shell: Shell) -> Bool {
        navigationControllers(in: shell.window.rootViewController).contains { $0.transitionCoordinator != nil }
    }

    /// A chip for a companion's own skill, tapped in an ordinary chat, pushes that companion and
    /// presents its Companions sheet on the Skills tab in the same moment. SwiftUI can drop a sheet
    /// asked for while its screen is still sliding in, so every tap must end with the sheet up.
    func testSkillChipOpensTheCompanionsSkillsTabOnPhone() async throws {
        try await checkSkillChipOpensTheCompanionsSkillsTab(width: 390)
    }

    func testSkillChipOpensTheCompanionsSkillsTabBesideTheList() async throws {
        try await checkSkillChipOpensTheCompanionsSkillsTab(width: 1024)
    }

    private func checkSkillChipOpensTheCompanionsSkillsTab(width: CGFloat) async throws {
        executionTimeAllowance = 400
        defer { setAccessibilityAutomation(false) }
        let skillRow = ChatRow(id: "skill-row", role: "system", kind: "tool", body: "",
                               tool: ChatTool(id: "call-skill", kind: "read", status: "completed", title: "Read SKILL.md"),
                               skill_uses: [ChatSkillUse(name: "triage", path: "/home/me/.verde/companions/juniper/skills/triage/SKILL.md",
                                                         companion_id: "juniper", open: "companion")])
        let skills = CompanionSkillsView(companion_id: "juniper", loaded: true, supported: true,
                                         skills: [CompanionSkill(name: "triage", path: "skills/triage", fingerprint: "fp")], total: 1,
                                         opened: CompanionOpenedSkill(name: "triage", path: "skills/triage", content: "# Triage", fingerprint: "fp"))
        // The recorded chat is an ordinary chat here: Juniper's own is another one.
        let shell = try await launch(width: width, rpc: OneCompanionRPC(threadID: "juniper-thread")) { core in
            core.extraRows = [skillRow]
            core.companionSkills = skills
        }
        let chat = HostRoute(host: "alpha", route: .thread(workspace: chatWS, thread: chatThread))
        let target = HostRoute(host: "alpha", route: .companionTarget("juniper"))
        func presented() -> UIViewController? { shell.window.rootViewController?.presentedViewController }
        for attempt in 1...3 {
            try await settleSteadily(shell)
            shell.navigation.path = [chat]
            try await settleSteadily(shell)
            // The test finds and taps the chip as VoiceOver would, with the accessibility tree on
            // only for that: kept on, building it slows the main thread enough to stall slides.
            setAccessibilityAutomation(true)
            var chip: NSObject?
            try await waitUntil("chip shown (\(attempt) at \(width))", timeout: 20) {
                chip = self.element(in: shell.window) { $0.accessibilityLabel == "Open skill triage" }
                return chip != nil
            }
            guard let chip else { return }
            XCTAssertNil(presented(), "nothing is presented over the chat")
            XCTAssertTrue(chip.accessibilityActivate(), "the chip takes the tap")
            setAccessibilityAutomation(false)
            let tapped = Date()
            // When each part first held, in seconds after the tap. A busy simulator host can take
            // half a minute for the first push and sheet, so this waits long enough not to flake.
            var marks: [String: Double] = [:]
            let opened = await poll(seconds: 60) {
                let t = Date().timeIntervalSince(tapped)
                let c = ["path": shell.navigation.path == [chat, target], "settled": self.stackSettled(shell), "sheet": presented() != nil,
                         "open": shell.navigation.companionSurface.companionsOpen,
                         "state": shell.companion.skillsStates["alpha\njuniper"] != nil,
                         "selected": shell.companion.skillsStates["alpha\njuniper"]?.selected == "triage"]
                for (k, v) in c where v && marks[k] == nil { marks[k] = t }
                return c["path"]! && c["settled"]! && c["sheet"]! && c["selected"]!
            }
            XCTAssertTrue(opened, "companion pushed with its Skills tab presented (\(attempt) at \(width)): "
                + "path \(shell.navigation.path == [chat, target]), settled \(stackSettled(shell)), sheet \(presented() != nil), "
                + "companionsOpen \(shell.navigation.companionSurface.companionsOpen), "
                + "selected \(shell.companion.skillsStates["alpha\njuniper"]?.selected ?? "nil"), marks \(marks); \(diagnosis(shell))")
            // Still up a moment later: not a presentation that was dropped after it began.
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertNotNil(presented(), "the Companions sheet stays up; \(diagnosis(shell))")
            XCTAssertEqual(shell.navigation.companionSurface.browserPath, ["juniper"])
            XCTAssertEqual(shell.navigation.companionSurface.tabs["juniper"], .skills)
            XCTAssertNil(shell.navigation.companionSurface.skillRequest, "the Skills tab took the request")
            shell.navigation.companionSurface.companionsOpen = false
            try await waitUntil("sheet closed (\(attempt) at \(width))", timeout: 10) { presented() == nil }
            shell.companion.skillsStates["alpha\njuniper"]?.close()
        }
    }

    // MARK: The companion in a chat's bar and in its own

    /// The element's frame, looked up with the accessibility tree on only for that.
    private func frame(_ shell: Shell, _ message: String, _ match: @escaping (NSObject) -> Bool) async throws -> CGRect {
        setAccessibilityAutomation(true)
        defer { setAccessibilityAutomation(false) }
        var found: NSObject?
        try await waitUntil(message, timeout: 20) {
            found = self.element(in: shell.window, match)
            return found != nil
        }
        if found == nil {
            let bar = barDiagnosis(shell)
            saveScreen(shell, "missing", afterScreenUpdates: false)
            // Looks once more with the tree built afresh; the test has already failed.
            setAccessibilityAutomation(false)
            try await Task.sleep(for: .seconds(1))
            setAccessibilityAutomation(true)
            let later = await poll(seconds: 5) { self.element(in: shell.window, match) != nil }
            saveScreen(shell, "looked-again", afterScreenUpdates: true)
            print("companion nav: \(message) not found; with accessibility off and on again: "
                + "\(later ? "found" : "still missing"); \(bar); \(diagnosis(shell))")
        }
        return try XCTUnwrap(found, message).accessibilityFrame
    }

    /// Juniper's item in the top bar: the face in a chat's bar, or the avatar + name in its own. SwiftUI's
    /// accessibility nodes don't report identifiers in process, so this goes by label and place.
    private func juniperInBar(_ window: UIWindow) -> (NSObject) -> Bool {
        { ($0.accessibilityLabel ?? "").hasPrefix("Juniper, ") && $0.accessibilityFrame.midY < window.frame.minY + 120 }
    }

    /// Tapping the companion in a chat's bar opens its chat with the icon in the same place and size.
    private func checkCompanionKeepsItsPlace(width: CGFloat, under: [HostRoute] = []) async throws {
        // The chat is an ordinary chat here: Juniper's own is another one.
        let shell = try await launch(width: width, rpc: OneCompanionRPC(threadID: "juniper-thread"))
        try await settleSteadily(shell)
        shell.navigation.path = under + [chat]
        try await settleSteadily(shell)
        let inChat = try await frame(shell, "companion in the chat's bar at \(width)", juniperInBar(shell.window))
        let agents = try await frame(shell, "Agents at \(width)") { $0.accessibilityLabel == "Show linked agents" }
        XCTAssertEqual(inChat.width, CompanionBarFace.slot, accuracy: 1)
        XCTAssertEqual(inChat.height, CompanionBarFace.slot, accuracy: 1)
        XCTAssertLessThan(inChat.midX, shell.window.frame.minX + width / 2, "leading, after Back")
        XCTAssertGreaterThan(agents.minX, inChat.maxX, "Agents stays on the right")

        // A loaded simulator can take over 10 s to finish the push. SwiftUI can also drop a push made
        // while the bar is still settling (see openLoadedConversation): then go back and tap again.
        var opened = false
        for _ in 0..<3 where !opened {
            try await settleSteadily(shell)
            setAccessibilityAutomation(true)
            let button = element(in: shell.window, juniperInBar(shell.window))
            XCTAssertEqual(button?.accessibilityActivate(), true)
            setAccessibilityAutomation(false)
            opened = await poll(seconds: 20) { isCompanionRoute(shell.navigation.path.last?.route) && self.stackSettled(shell) }
            if !opened {
                print("companion nav: tap not shown after 20 s; \(diagnosis(shell))")
                await watchStack(shell, "tap not shown after 20 s")
                shell.navigation.path = under + [chat]
            }
        }
        XCTAssertTrue(opened, "the companion opens at \(width); \(diagnosis(shell))")
        try await settleSteadily(shell)
        // The face is the leading 44-point slot of the avatar + name button.
        let own = try await frame(shell, "companion in its own bar at \(width)", juniperInBar(shell.window))
        XCTAssertEqual(own.minX, inChat.minX, accuracy: 1, "same x at \(width)")
        XCTAssertEqual(own.midY, inChat.midY, accuracy: 1, "same y at \(width)")
        XCTAssertEqual(own.height, inChat.height, accuracy: 1, "same height at \(width)")
    }

    func testCompanionKeepsItsPlaceFromChatToItsOwnChatOnPhone() async throws {
        executionTimeAllowance = 120
        try await checkCompanionKeepsItsPlace(width: 390)
    }

    func testCompanionKeepsItsPlaceWithTheSidebarHiddenOnIPad() async throws {
        executionTimeAllowance = 120
        UserDefaults.standard.set(true, forKey: "layout.sidebar.collapsed")
        defer { UserDefaults.standard.set(false, forKey: "layout.sidebar.collapsed") }
        // Opened over another screen, so the chat has Back as the companion will.
        try await checkCompanionKeepsItsPlace(width: 1024, under: [HostRoute(host: "alpha", route: .workspace(chatWS))])
    }

    /// Nothing to show means no item in the bar, not an empty slot.
    func testChatBarLeavesTheCompanionOutWhenThereIsNone() async throws {
        let button = CompanionHeaderButton(workspace: chatWS, thread: chatThread)
        XCTAssertFalse(button.isShown(nil, adaptive: AdaptiveContext()))
        let shell = try await launch(width: 390, rpc: OneCompanionRPC(threadID: "juniper-thread"))
        let live = LiveVoice(companion: shell.companion, speech: CompanionVoice())
        let entry = CompanionHeaderEntry(model: shell.companion, voice: CompanionVoice(), live: live, open: {}, settings: {})
        XCTAssertTrue(button.isShown(entry, adaptive: AdaptiveContext()))
        // The list column beside the chat already shows it.
        XCTAssertFalse(button.isShown(entry, adaptive: AdaptiveContext(tier: .split, slotVisible: true)))
        // Its own chat never shows it a second time.
        let own = CompanionHeaderButton(workspace: chatWS, thread: "juniper-thread")
        XCTAssertFalse(own.isShown(entry, adaptive: AdaptiveContext()))
    }

    /// The first accessibility element under `root` that `match` accepts.
    private func element(in root: NSObject, _ match: (NSObject) -> Bool) -> NSObject? {
        var stack: [NSObject] = [root]
        var seen = Set<ObjectIdentifier>()
        while let next = stack.popLast() {
            guard seen.insert(ObjectIdentifier(next)).inserted else { continue }
            if next.isAccessibilityElement, match(next) { return next }
            if let view = next as? UIView, view.isHidden { continue }
            if let children = next.accessibilityElements as? [NSObject] { stack.append(contentsOf: children) }
            let count = next.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                stack.append(contentsOf: (0..<count).compactMap { next.accessibilityElement(at: $0) as? NSObject })
            }
            if let view = next as? UIView { stack.append(contentsOf: view.subviews) }
        }
        return nil
    }

    func testDraftTranscriptAndTabsSurviveSizeClassChanges() async throws {
        // Often the first root-view launch of a full run (see launch), plus three widths.
        executionTimeAllowance = 120
        let shell = try await launch(width: 1024)
        let model = try await openLoadedConversation(shell)
        model.input.edit("Half-written thought", selection: NSRange(location: 20, length: 0))
        shell.navigation.companionSurface.tabs["juniper"] = .memory
        let rows = try XCTUnwrap(model.thread).rows.map(\.id)

        // Beside the list → one stack → beside the list again (an iPad split or a rotated phone).
        for width: CGFloat in [390, 700, 1024] {
            shell.window.frame = CGRect(x: 0, y: 0, width: width, height: 900)
            // The root has laid out at the new width and its stack shows the route, not a fixed sleep.
            try await waitUntil("laid out at \(width)", timeout: 10) {
                shell.window.rootViewController?.view.bounds.width == width
            }
            try await settleSteadily(shell)
            XCTAssertEqual(shell.navigation.path, [companionRoute], "the route stays at \(width)")
            assertNoSheet(shell, "width \(width)")
            XCTAssertTrue(conversation(shell) === model, "the same conversation at \(width)")
            XCTAssertEqual(model.input.text, "Half-written thought", "the draft at \(width)")
            XCTAssertEqual(model.thread?.rows.map(\.id), rows, "the transcript at \(width)")
        }

        // Closed and opened again: the same surface (tabs, draft, reading position).
        shell.navigation.path = []
        try await waitUntil("closed", timeout: 10) { shell.navigation.path.isEmpty && self.stackSettled(shell) }
        try await settleSteadily(shell)
        shell.navigation.openCompanion(host: "alpha")
        try await waitUntil("opened again", timeout: 10) {
            shell.navigation.path == [self.companionRoute] && self.stackSettled(shell)
        }
        if !stackSettled(shell) { print("companion nav: not opened again; \(diagnosis(shell))") }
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

    // MARK: Words said before there is a conversation

    private func textShown(_ words: String, in view: UIView) -> Bool {
        if (view as? UITextView)?.text == words || (view as? UITextField)?.text == words { return true }
        return view.subviews.contains { textShown(words, in: $0) }
    }

    /// Hold-to-talk on a companion that has no chat yet: the words land in its message field and stay
    /// there, unsent, also after the screen was closed and opened again.
    func testATranscriptWithoutAConversationStaysInTheMessageField() async throws {
        let shell = try await launch(width: 402, rpc: OneCompanionRPC(threadID: ""))
        let words = "Check the build on Lightning"
        shell.voice.pendingPrompt = words
        for visit in 1...2 {
            var pushed = false
            for _ in 0..<3 where !pushed {
                try await settleSteadily(shell)
                shell.navigation.openCompanion(host: companionRoute.host)
                pushed = await poll(seconds: 5) { shell.navigation.path == [self.companionRoute] && self.stackSettled(shell) }
                if !pushed { shell.navigation.path = [] }
            }
            XCTAssertTrue(pushed, "visit \(visit); \(diagnosis(shell))")
            try await waitUntil("words in the field, visit \(visit)", timeout: 10) { self.textShown(words, in: shell.window) }
            // The refused send has settled by now, and the words are still there.
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(textShown(words, in: shell.window))
            shell.navigation.path = []
            try await settleSteadily(shell)
        }
        XCTAssertEqual(shell.harness.core.events.count { if case .send = $0 { return true }; return false }, 0)
    }
}
