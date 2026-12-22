import SwiftUI
import UIKit
import XCTest
@testable import VerdeApp

/// On-screen check for mobile navigation v2 (not part of the normal run): renders the real root
/// view with two fake paired devices ("Lightning" and "SLS", both serving the K-09 fixtures) and
/// writes PNGs of the chat list and of an SLS chat opened like a notification tap.
/// Run with `TEST_RUNNER_VERDE_NAV_SHOTS=<dir> xcodebuild test-without-building …
/// -only-testing:Tests/NavScreenshotTests`; on an iPad the scene turns to landscape first.
@MainActor
final class NavScreenshotTests: XCTestCase {
    @MainActor private final class QuietPush: PushSystem {
        func authorization() async -> PushAuthorization { .denied }
        func requestAuthorization() async -> Bool { false }
        func registerForRemoteNotifications() {}
    }

    func testCaptureNavigationScreens() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the navigation screens.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad {
            for window in scene.windows { window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { error in
                print("nav shots: landscape request failed: \(error.localizedDescription)")
            }
            try await Task.sleep(for: .seconds(3))
        }
        let screen = scene.coordinateSpace.bounds.size
        let orientation = screen.width > screen.height ? "landscape" : "portrait"
        let sizes: [(String, CGSize)] = pad
            ? [("ipad-" + orientation, screen), ("ipad-split-wide", CGSize(width: 900, height: screen.height)),
               ("ipad-split-narrow", CGSize(width: 680, height: screen.height))]
            : [("iphone-portrait", screen)]

        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Lightning"),
                                                                          SavedHost(id: "beta", label: "SLS")], active: "alpha")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            CoreHost(core: ChatCore(saved), store: store, transport: NullTransport(),
                     storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("both devices ready", timeout: 10) {
            hosts.rows.count == 2 && hosts.rows.allSatisfy { $0.view?.phase == "ready" }
        }
        let companion = CompanionModel(browse: browse)
        let voice = CompanionVoice()
        let live = LiveVoice(companion: companion, speech: voice)
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())

        for (name, size) in sizes {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            window.windowLevel = .alert + 1
            window.rootViewController = UIHostingController(rootView: RootView(hosts: hosts, browse: browse, push: push, companion: companion,
                                                                               companionVoice: voice, live: live))
            window.makeKeyAndVisible()
            try await Task.sleep(for: .seconds(3))
            try snap(window, URL(fileURLWithPath: dir).appendingPathComponent(name + "-list.png"))
            PushInbox.shared.open(PushTarget(hostID: "beta", workspaceID: "fixture-ws", threadID: "layout-thread", turnID: nil,
                                             kind: "turn_completed", action: .open))
            try await Task.sleep(for: .seconds(3))
            try snap(window, URL(fileURLWithPath: dir).appendingPathComponent(name + "-chat.png"))
            window.isHidden = true
            window.rootViewController = nil
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// Reply to a passage: a chat on "Lightning" with a pending reply chip in the composer and two
    /// sent quoted messages (one quoting this chat, one quoting a message from "SLS").
    func testCaptureReplyScreens() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the reply screens.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let screen = scene.coordinateSpace.bounds.size
        let sizes: [(String, CGSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [("ipad-reply", screen), ("ipad-split-narrow-reply", CGSize(width: 680, height: screen.height))]
            : [("iphone-reply", screen)]
        let plan = "Plan: land the reply chip first, then the quote block. Both read from the core, so a restart keeps them."
        var source = ChatRow(id: "reply-source", role: "assistant", author: "Codex", body: plan)
        source.message_id = "m-plan"
        var mine = ChatRow(id: "reply-mine", role: "user", body: "Yes, chip first. Keep the draft when it's cancelled.")
        mine.reply_to = ChatReplyTo(host_id: "rt-lightning", workspace_id: chatWS, thread_id: chatThread, message_id: "m-plan",
                                    quote: "land the reply chip first, then the quote block.", author: "Codex")
        var other = ChatRow(id: "reply-other", role: "user", body: "Same order as on the other machine.")
        other.reply_to = ChatReplyTo(host_id: "rt-sls", workspace_id: "fixture-ws", thread_id: "layout-thread", message_id: "m-elsewhere",
                                     quote: "Ship the quote block after the chip.", author: "Claude")
        let pending = ChatReply(message_id: "m-plan", quote: "Both read from the core, so a restart keeps them.", author: "Codex")

        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Lightning"),
                                                                          SavedHost(id: "beta", label: "SLS")], active: "alpha")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            let core = ChatCore(saved)
            core.runtimeID = saved.id == "alpha" ? "rt-lightning" : "rt-sls"
            if saved.id == "alpha" { core.canReply = true; core.reply = pending; core.extraRows = [source, mine, other] }
            return CoreHost(core: core, store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("both devices ready", timeout: 10) {
            hosts.rows.count == 2 && hosts.rows.allSatisfy { $0.view?.phase == "ready" }
        }
        for (name, size) in sizes {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            window.windowLevel = .alert + 1
            window.rootViewController = UIHostingController(rootView: NavigationStack {
                TranscriptScreen(browse: browse.pinned("alpha"), workspaceID: chatWS, threadID: chatThread)
            })
            window.makeKeyAndVisible()
            try await Task.sleep(for: .seconds(4))
            try snap(window, URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            window.isHidden = true
            window.rootViewController = nil
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// A daemon that always lists one companion ("Juniper") on the chat fixture's thread.
    private final class OneCompanionRPC: CompanionRPC {
        private let name: String
        init(name: String = "Juniper") { self.name = name }

        func call(_ method: CompanionMethod, params: Data) async throws -> Data {
            switch method {
            case .list:
                return Data("""
                {"revision":3,"active_id":"juniper","companions":[{"id":"juniper","name":"\(name)","look":"moss",
                 "workspace_id":"\(chatWS)","thread_id":"\(chatThread)","sort_index":1}]}
                """.utf8)
            case .linksList: return Data(#"{"links":[]}"#.utf8)
            case .skillsRefresh, .skillOpen: return Data("{}".utf8)
            // The companion wrote the file while it was being edited.
            case .skillWrite: throw CompanionRPCError.remote(code: "skill_conflict")
            default: throw CompanionRPCError.remote(code: "unscripted")
            }
        }
    }

    /// The list header and the companion opened from a companion notification (the same entry the
    /// header avatar uses), on iPhone and on iPad full width and split. Uses only APIs the
    /// released build has, so the same test gives before and after shots.
    func testCaptureCompanionScreens() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the companion screens.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let screen = scene.coordinateSpace.bounds.size
        let sizes: [(String, CGSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [("ipad", screen), ("ipad-split-wide", CGSize(width: 900, height: screen.height)),
               ("ipad-split-narrow", CGSize(width: 680, height: screen.height))]
            : [("iphone", screen)]
        CompanionModel.makeRPC = { _, _ in OneCompanionRPC() }
        defer { CompanionModel.makeRPC = CompanionModel.liveRPC }
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Lightning"),
                                                                          SavedHost(id: "beta", label: "SLS")], active: "alpha")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            CoreHost(core: ChatCore(saved), store: store, transport: NullTransport(),
                     storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("both devices ready", timeout: 10) {
            hosts.rows.count == 2 && hosts.rows.allSatisfy { $0.view?.phase == "ready" }
        }
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())
        for (name, size) in sizes {
            let companion = CompanionModel(browse: browse)
            let voice = CompanionVoice()
            let live = LiveVoice(companion: companion, speech: voice)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            window.windowLevel = .alert + 1
            window.rootViewController = UIHostingController(rootView: RootView(hosts: hosts, browse: browse, push: push, companion: companion,
                                                                               companionVoice: voice, live: live))
            window.makeKeyAndVisible()
            try await waitUntil("companion roster", timeout: 10) { companion.active != nil }
            try await Task.sleep(for: .seconds(2))
            try snap(window, URL(fileURLWithPath: dir).appendingPathComponent(name + "-header.png"))
            PushInbox.shared.open(PushTarget(hostID: "alpha", workspaceID: chatWS, threadID: chatThread, turnID: nil,
                                             kind: "turn_completed", action: .open, companionID: "juniper"))
            try await Task.sleep(for: .seconds(4))
            // A sheet is its own presented controller: draw the window with it.
            try snap(window, URL(fileURLWithPath: dir).appendingPathComponent(name + "-companion.png"))
            window.isHidden = true
            window.rootViewController = nil
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// The companion's Skills tab (companion screen → Companions sheet → the companion → Skills) with
    /// fake skills: the list, an open skill, the editor, and the empty and error states, in light and
    /// dark, on whatever device runs it (iPhone, or iPad full width and a narrow split). Files are
    /// `<size>-<scheme>-skills-<state>.png`.
    func testCaptureSkillsScreens() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the Skills screens.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let screen = scene.coordinateSpace.bounds.size
        let sizes: [(String, CGSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [("ipad", screen), ("ipad-split-narrow", CGSize(width: 680, height: screen.height))]
            : [("iphone", screen)]
        CompanionModel.makeRPC = { _, _ in OneCompanionRPC() }
        let appearance = AppearanceSettings.shared
        let savedMode = appearance.mode
        defer {
            CompanionModel.makeRPC = CompanionModel.liveRPC
            appearance.mode = savedMode
        }
        let skillMD = """
        ---
        name: triage
        description: Sorts new bug reports by area and severity, and drafts the first reply.
        ---

        # Triage

        When a new issue arrives:

        1. Read the report and any linked logs. Never paste tokens or user content into the reply.
        2. Pick one area label: `ios`, `android`, `desktop`, `daemon` or `web`.
        3. Pick a severity:
           - **S1** data loss, crash on launch, or a security problem
           - **S2** a feature is broken with no workaround
           - **S3** everything else
        4. Draft a first reply that thanks the reporter, restates the problem in one sentence and
           asks for the one missing detail (version, device, steps), if any.

        Keep replies under 80 words. Don't promise dates.
        """
        let listed = [
            CompanionSkill(name: "triage", description: "Sorts new bug reports by area and severity, and drafts the first reply.",
                           path: "skills/triage", other_files: 2, fingerprint: "fp-triage"),
            CompanionSkill(name: "release-notes", description: "Writes release notes from merged commits since the last tag.",
                           path: "skills/release-notes", fingerprint: "fp-notes"),
            CompanionSkill(name: "weekly-review",
                           description: "Every Friday, reads the week's merged work, open reviews and failing checks across every workspace, "
                               + "then writes a short summary with what shipped, what is stuck and who it is waiting on, plus a list of "
                               + "follow-ups for Monday morning so nothing slips over the weekend.",
                           path: "skills/weekly-review", fingerprint: "fp-weekly"),
            CompanionSkill(name: "deploy-checklist", path: "skills/deploy-checklist", problem: "invalid_frontmatter"),
        ]
        let opened = CompanionOpenedSkill(name: "triage", path: "skills/triage", content: skillMD, fingerprint: "fp-triage")
        let full = CompanionSkillsView(companion_id: "juniper", loaded: true, supported: true, skills: listed,
                                       total: Int64(listed.count), opened: opened)
        let empty = CompanionSkillsView(companion_id: "juniper", loaded: true, supported: true)
        let failed = CompanionSkillsView(companion_id: "juniper", supported: true,
                                         error: LocalError(code: "timeout", message: "The computer didn't answer."))

        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Lightning")], active: "alpha")))
        var core: ChatCore?
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            let made = ChatCore(saved)
            core = made
            return CoreHost(core: made, store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("device ready", timeout: 10) { hosts.rows.first?.view?.phase == "ready" }
        let store = try XCTUnwrap(hosts.session("alpha")?.store)
        let fake = try XCTUnwrap(core)
        /// What the core holds and has published: the screen reads the snapshot, a call's wait asks the core.
        func show(_ view: CompanionSkillsView) throws {
            fake.companionSkills = view
            store.apply(["companion_skills": try encoded(CompanionSkillsQuery(api_version: 1, revision: "1", data: view, error: nil))],
                        notifications: [])
        }
        // A connected device that may edit (Edit and Remove show).
        store.apply(["companion": Data(#"{"api_version":1,"revision":"1","data":{"supported":true,"can_edit":true}}"#.utf8)],
                    notifications: [])
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())
        let schemes: [(String, AppearanceMode, UIUserInterfaceStyle)] = [("light", .light, .light), ("dark", .dark, .dark)]
        for (size, frame) in sizes {
            for (scheme, mode, style) in schemes {
                appearance.mode = mode
                try show(full)
                let companion = CompanionModel(browse: browse)
                let voice = CompanionVoice()
                let navigation = AppNavigation()
                // The Companions sheet reopens on its last companion and tab.
                navigation.companionSurface.browserPath = ["juniper"]
                navigation.companionSurface.tabs["juniper"] = .skills
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: frame)
                window.windowLevel = .alert + 1
                window.overrideUserInterfaceStyle = style
                window.rootViewController = UIHostingController(rootView: RootView(
                    hosts: hosts, browse: browse, push: push, companion: companion, companionVoice: voice,
                    live: LiveVoice(companion: companion, speech: voice), navigation: navigation))
                window.makeKeyAndVisible()
                // The first launch on a fresh simulator can take a while to load the roster.
                try await waitUntil("companion roster", timeout: 30) { companion.active != nil }
                navigation.openCompanion(host: "alpha")
                try await waitUntil("companion screen", timeout: 10) { navigation.companionOnTop }
                try await Task.sleep(for: .seconds(1))
                navigation.companionSurface.companionsOpen = true
                try await waitUntil("Skills tab shown", timeout: 10) { !companion.skillsStates.isEmpty }
                let state = companion.skillsState(for: "juniper")
                let prefix = "\(size)-\(scheme)-skills-"
                func capture(_ name: String) async throws {
                    // Let the push and sheet animations finish before drawing.
                    try await Task.sleep(for: .seconds(1.5))
                    try snap(window, URL(fileURLWithPath: dir).appendingPathComponent(prefix + name + ".png"))
                }
                try await capture("list")

                await state.select("triage")
                XCTAssertNil(state.openError, "the fake skill opens")
                try await capture("open")

                state.edit(opened)
                XCTAssertTrue(state.editing)
                try await waitUntil("editor sheet", timeout: 10) { sheets(window) == 2 }
                try await capture("editor")
                // The file changed while it was open: the save is refused and the draft stays.
                state.setText(opened.content + "\n5. Ask which build they are on when the report doesn't say.\n")
                await state.save()
                XCTAssertTrue(state.conflict, "the fake host refuses the save as changed")
                try await capture("editor-conflict")
                state.discard()
                try await waitUntil("editor closed", timeout: 10) { sheets(window) == 1 }
                state.close()

                try show(empty)
                try await capture("empty")
                try show(failed)
                try await capture("error")

                window.isHidden = true
                window.rootViewController = nil
            }
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// A companion name at the 32-byte limit in the companion screen's header and in the Companions
    /// sheet's centred title, beside the Live pill: it must end in an ellipsis, not run into the pill.
    /// Files are `<size>-<scheme>-long-name-{screen,sheet}.png`.
    func testCaptureLongCompanionName() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the long-name headers.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let screen = scene.coordinateSpace.bounds.size
        let sizes: [(String, CGSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [("ipad", screen), ("ipad-split-narrow", CGSize(width: 680, height: screen.height))]
            : [("iphone", screen)]
        // Wide letters fill the most room the 32-byte limit allows.
        let longName = ProcessInfo.processInfo.environment["VERDE_LONG_NAME"] ?? "Maximilian Featherstonehaugh III"
        XCTAssertLessThanOrEqual(longName.utf8.count, CompanionRow.nameLimit)
        CompanionModel.makeRPC = { _, _ in OneCompanionRPC(name: longName) }
        let appearance = AppearanceSettings.shared
        let savedMode = appearance.mode
        defer {
            CompanionModel.makeRPC = CompanionModel.liveRPC
            appearance.mode = savedMode
        }
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Lightning")], active: "alpha")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            CoreHost(core: ChatCore(saved), store: store, transport: NullTransport(),
                     storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("device ready", timeout: 10) { hosts.rows.first?.view?.phase == "ready" }
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())
        let schemes: [(String, AppearanceMode, UIUserInterfaceStyle)] = [("light", .light, .light), ("dark", .dark, .dark)]
        for (size, frame) in sizes {
            for (scheme, mode, style) in schemes {
                appearance.mode = mode
                let companion = CompanionModel(browse: browse)
                let voice = CompanionVoice()
                let navigation = AppNavigation()
                navigation.companionSurface.browserPath = ["juniper"]
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: frame)
                window.windowLevel = .alert + 1
                window.overrideUserInterfaceStyle = style
                window.rootViewController = UIHostingController(rootView: RootView(
                    hosts: hosts, browse: browse, push: push, companion: companion, companionVoice: voice,
                    live: LiveVoice(companion: companion, speech: voice), navigation: navigation))
                window.makeKeyAndVisible()
                try await waitUntil("companion roster", timeout: 30) { companion.active != nil }
                navigation.openCompanion(host: "alpha")
                try await waitUntil("companion screen", timeout: 10) { navigation.companionOnTop }
                let prefix = URL(fileURLWithPath: dir).appendingPathComponent("\(size)-\(scheme)-long-name-")
                try await Task.sleep(for: .seconds(1.5))
                try snap(window, URL(fileURLWithPath: prefix.path + "screen.png"))
                navigation.companionSurface.companionsOpen = true
                try await waitUntil("Companions sheet", timeout: 10) { sheets(window) == 1 }
                try await Task.sleep(for: .seconds(1.5))
                try snap(window, URL(fileURLWithPath: prefix.path + "sheet.png"))
                window.isHidden = true
                window.rootViewController = nil
            }
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// The Memory editor after a save refused because the companion wrote the file meanwhile: the
    /// warning, the kept draft and "Reload, drop my draft", presented as the sheet the Companions
    /// screen uses, in light and dark. Files are `<size>-<scheme>-memory-editor-conflict.png`.
    func testCaptureMemoryConflict() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the Memory conflict.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let screen = scene.coordinateSpace.bounds.size
        let sizes: [(String, CGSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [("ipad", screen), ("ipad-split-narrow", CGSize(width: 680, height: screen.height))]
            : [("iphone", screen)]
        let body = """
        # Juniper

        Calm, direct and brief. Lead with the answer, then the detail.
        Ask before anything that can't be undone.
        """
        let schemes: [(String, UIUserInterfaceStyle)] = [("light", .light), ("dark", .dark)]
        for (size, frame) in sizes {
            for (scheme, style) in schemes {
                let draft = CompanionMemoryDraft(file: CompanionMemoryFile(file: "soul", title: "Soul", body: body, fingerprint: "s1"),
                                                 write: { _, _ in "memory_conflict" }, refresh: { nil }, current: { nil })
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: frame)
                window.windowLevel = .alert + 1
                window.overrideUserInterfaceStyle = style
                window.rootViewController = UIHostingController(rootView: VerdeTheme.background.ignoresSafeArea()
                    .sheet(isPresented: .constant(true)) { CompanionMemoryEditor(draft: draft) })
                window.makeKeyAndVisible()
                try await waitUntil("editor sheet", timeout: 10) {
                    window.rootViewController?.presentedViewController.map { !$0.isBeingPresented } ?? false
                }
                draft.text = body + "\nKeep weekend messages short.\n"
                let saved = await draft.save()
                XCTAssertFalse(saved)
                XCTAssertTrue(draft.conflict, "the fake host refuses the save as changed")
                try await Task.sleep(for: .seconds(1.5))
                try snap(window, URL(fileURLWithPath: dir).appendingPathComponent("\(size)-\(scheme)-memory-editor-conflict.png"))
                window.rootViewController?.dismiss(animated: false)
                window.isHidden = true
                window.rootViewController = nil
            }
        }
    }

    /// How many sheets are stacked over the window's root.
    private func sheets(_ window: UIWindow) -> Int {
        var count = 0
        var top = window.rootViewController?.presentedViewController
        while let shown = top, !shown.isBeingDismissed { count += 1; top = shown.presentedViewController }
        return count
    }

    private func snap(_ window: UIWindow, _ url: URL) throws {
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try XCTUnwrap(image.pngData()).write(to: url)
    }
}
