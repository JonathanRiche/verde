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

    /// A daemon that always lists one companion ("Juniper"), on the chat fixture's thread unless told otherwise.
    private final class OneCompanionRPC: CompanionRPC {
        private let name: String
        private let threadID: String
        init(name: String = "Juniper", threadID: String = chatThread) {
            self.name = name
            self.threadID = threadID
        }

        func call(_ method: CompanionMethod, params: Data) async throws -> Data {
            switch method {
            case .list:
                return Data("""
                {"revision":3,"active_id":"juniper","companions":[{"id":"juniper","name":"\(name)","look":"moss",
                 "workspace_id":"\(chatWS)","thread_id":"\(threadID)","sort_index":1}]}
                """.utf8)
            case .linksList: return Data(#"{"links":[]}"#.utf8)
            case .skillsRefresh, .skillOpen, .filesRefresh, .filesMore: return Data("{}".utf8)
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

    /// The companion's Files tab with invented files: every row kind (images, a video, documents, a missing
    /// file), the empty states, and the sections menu with `Files`, in light and dark. Files are
    /// `<size>-<scheme>-files-<state>.png`.
    func testCaptureFilesScreens() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the Files screens.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        executionTimeAllowance = 300
        let screen = scene.coordinateSpace.bounds.size
        let sizes: [(String, CGSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [("ipad", screen), ("ipad-split-narrow", CGSize(width: 680, height: screen.height))]
            : [("iphone", screen)]
        CompanionModel.makeRPC = { _, _ in OneCompanionRPC() }
        // The test opens the sections menu as VoiceOver would.
        setAccessibilityAutomation(true)
        let appearance = AppearanceSettings.shared
        let savedMode = appearance.mode
        defer {
            CompanionModel.makeRPC = CompanionModel.liveRPC
            setAccessibilityAutomation(false)
            appearance.mode = savedMode
            MediaPreviewStore.shared.clear(host: "alpha")
            AttachmentImageCache.shared.clear()
        }
        let minute: Int64 = 60_000
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func shared(_ name: String, kind: String = "path", mime: String = "", size: Int64? = nil, by: String = "companion", sender: String = "",
                    ago: Int64, earlier: Bool = false, state: String = "available") -> CompanionSharedFile {
            CompanionSharedFile(key: name, kind: kind, name: name, path: kind == "path" ? "/home/me/garden/" + name : "", mime: mime, size: size,
                                shared_by: by, sender_name: sender, shared_at_ms: now - ago * minute, earlier: earlier,
                                workspace_id: chatWS, local_thread_id: chatThread, message_id: "m-" + name,
                                image_index: kind == "image" ? 0 : nil, state: state)
        }
        let listed = [
            shared("raised-beds.png", mime: "image/png", size: 482_000, ago: 3),
            shared("balcony-corner.jpg", kind: "image", mime: "image/jpeg", size: 1_240_000, by: "user", ago: 41),
            shared("watering-timelapse.mp4", mime: "video/mp4", size: 18_600_000, ago: 130),
            shared("planting-plan.pdf", mime: "application/pdf", size: 96_000, ago: 200),
            shared("a-rather-long-name-for-the-spring-seed-order-and-delivery-notes.md", mime: "text/markdown", size: 4_300, ago: 1_500, earlier: true),
            shared("frost-dates.csv", mime: "text/csv", size: 900, by: "other", sender: "Fern", ago: 2_900, earlier: true),
            shared("old-sketch.png", mime: "image/png", ago: 4_400, state: "missing"),
        ]
        // Invented pictures, put where the chat's loaders keep theirs.
        func picture(_ size: CGSize, _ sky: UIColor, _ ground: UIColor) -> UIImage {
            UIGraphicsImageRenderer(size: size).image { context in
                sky.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                ground.setFill()
                context.fill(CGRect(x: 0, y: size.height * 0.6, width: size.width, height: size.height * 0.4))
                UIColor.systemYellow.setFill()
                context.cgContext.fillEllipse(in: CGRect(x: size.width * 0.55, y: size.height * 0.15, width: size.height * 0.3, height: size.height * 0.3))
            }
        }
        for (index, image) in [(0, picture(CGSize(width: 320, height: 240), .systemTeal, .systemGreen)),
                               (2, picture(CGSize(width: 240, height: 320), .systemIndigo, .systemBrown))] {
            let file = listed[index]
            let target = MediaTarget(hostID: "alpha", workspaceID: chatWS, hostLabel: nil)
            MediaPreviewStore.shared.keep(companionFilePreviewKey(path: file.path, target: target, messageID: file.message_id),
                                          host: "alpha", MediaThumbnail(image: image))
        }
        let photo = try XCTUnwrap(picture(CGSize(width: 400, height: 300), .systemOrange, .systemMint).jpegData(compressionQuality: 0.9))
        AttachmentImageCache.shared.store(photo, key: attachmentKey(workspaceID: chatWS, threadID: chatThread, messageID: listed[1].message_id, index: 0),
                                          mime: "image/jpeg")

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
        try await waitUntil("device ready", timeout: 60) { hosts.rows.first?.view?.phase == "ready" }
        let store = try XCTUnwrap(hosts.session("alpha")?.store)
        let fake = try XCTUnwrap(core)
        func show(_ files: [CompanionSharedFile], filter: CompanionFilesFilter = .all) throws {
            let view = CompanionFilesView(companion_id: "juniper", shared_by: filter.rawValue, loaded: true, supported: true, files: files)
            fake.companionFiles = view
            store.apply(["companion_files": try encoded(CompanionFilesQuery(api_version: 1, revision: "1", data: view, error: nil))],
                        notifications: [])
        }
        store.apply(["companion": Data(#"{"api_version":1,"revision":"1","data":{"supported":true,"can_edit":true}}"#.utf8)],
                    notifications: [])
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())
        let schemes: [(String, AppearanceMode, UIUserInterfaceStyle)] = [("light", .light, .light), ("dark", .dark, .dark)]
        for (size, frame) in sizes {
            for (scheme, mode, style) in schemes {
                appearance.mode = mode
                try show(listed)
                let companion = CompanionModel(browse: browse)
                let voice = CompanionVoice()
                let navigation = AppNavigation()
                navigation.companionSurface.browserPath = ["juniper"]
                navigation.companionSurface.tabs["juniper"] = .files
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: frame)
                window.windowLevel = .alert + 1
                window.overrideUserInterfaceStyle = style
                window.rootViewController = UIHostingController(rootView: RootView(
                    hosts: hosts, browse: browse, push: push, companion: companion, companionVoice: voice,
                    live: LiveVoice(companion: companion, speech: voice), navigation: navigation))
                window.makeKeyAndVisible()
                try await waitUntil("companion roster", timeout: 60) { companion.active != nil }
                navigation.openCompanion(host: "alpha")
                try await waitUntil("companion screen", timeout: 60) { navigation.companionOnTop }
                try await Task.sleep(for: .seconds(1))
                navigation.companionSurface.companionsOpen = true
                try await waitUntil("Files tab shown", timeout: 60) { !companion.filesStates.isEmpty }
                let state = companion.filesState(for: "juniper")
                let prefix = "\(size)-\(scheme)-files-"
                func capture(_ name: String) async throws {
                    // Let the push and sheet animations finish before drawing.
                    try await Task.sleep(for: .seconds(1.5))
                    try snap(window, URL(fileURLWithPath: dir).appendingPathComponent(prefix + name + ".png"))
                }
                try await waitUntil("rows shown", timeout: 60) {
                    element(in: window) { $0.accessibilityLabel == "File planting-plan.pdf, from Juniper, 3 hours ago" } != nil
                }
                try await capture("list")

                try show([])
                try await capture("empty")
                state.pick(.user)
                try show([], filter: .user)
                try await capture("empty-from-you")
                state.pick(.all)
                try show(listed)

                // The sections menu, with Files checked.
                var more: NSObject?
                try await waitUntil("sections menu button", timeout: 60) {
                    more = element(in: window) { $0.accessibilityLabel == "More, Files" }
                    return more != nil
                }
                if let more { openMenu(more, in: window) }
                try await capture("more-menu")
                XCTAssertNotNil(element(in: window) { $0.accessibilityLabel == "Routines" }, "the sections menu is open")

                window.isHidden = true
                window.rootViewController = nil
            }
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// Opens the menu behind `button` like a tap; iOS before 17.4 has only VoiceOver's way.
    private func openMenu(_ button: NSObject, in window: UIWindow) {
        let center = CGPoint(x: button.accessibilityFrame.midX, y: button.accessibilityFrame.midY)
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            if #available(iOS 17.4, *), let control = view as? UIControl, control.showsMenuAsPrimaryAction,
               UIAccessibility.convertToScreenCoordinates(control.bounds, in: control).contains(center) {
                control.performPrimaryAction()
                return
            }
            stack.append(contentsOf: view.subviews)
        }
        _ = button.accessibilityActivate()
    }

    /// "Using skill" chips with fake data, in light and dark: the chips under a chat's collapsed tool
    /// group (the companion's own skill, a skill from a folder, and another companion's private skill
    /// that is only a label), the read-only skill sheet as Markdown and as Source, the sheet when the
    /// skill couldn't be read, and the companion's Skills tab a chip opened. Files are
    /// `<size>-<scheme>-skill-chips-<state>.png`.
    func testCaptureSkillChipScreens() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the skill chip screens.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let screen = scene.coordinateSpace.bounds.size
        let sizes: [(String, CGSize)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [("ipad", screen), ("ipad-split-narrow", CGSize(width: 680, height: screen.height))]
            : [("iphone", screen)]
        // The recorded chat is an ordinary chat here: Juniper's own is another one.
        CompanionModel.makeRPC = { _, _ in OneCompanionRPC(threadID: "juniper-thread") }
        // The test finds and taps the chip as VoiceOver would.
        setAccessibilityAutomation(true)
        defer { setAccessibilityAutomation(false) }
        let appearance = AppearanceSettings.shared
        let savedMode = appearance.mode
        defer {
            CompanionModel.makeRPC = CompanionModel.liveRPC
            appearance.mode = savedMode
        }
        let pdfSkill = """
        # PDF tools

        Use these steps for any PDF the user hands you:

        1. Check the file opens and count its pages before changing anything.
        2. For forms, list the field names first, then fill them in one pass.
        3. Merge or split with `qpdf`; never re-render pages as images.

        See [the field reference](reference/fields.md) for checkbox and date formats.
        """
        // How the host's Markdown renderer reads `pdfSkill` (the fake core otherwise answers one plain paragraph).
        func node(_ kind: String, text: String? = nil, level: UInt8? = nil, ordered: Bool? = nil, url: String? = nil,
                  _ children: [MarkdownNode] = []) -> MarkdownNode {
            MarkdownNode(kind: kind, start: 0, end: 0, text: text, level: level, ordered: ordered, url: url, children: children)
        }
        func para(_ children: MarkdownNode...) -> MarkdownNode { node("paragraph", children) }
        func text(_ value: String) -> MarkdownNode { node("text", text: value) }
        let pdfNodes = [node("document", [
            node("heading", level: 1, [text("PDF tools")]),
            para(text("Use these steps for any PDF the user hands you:")),
            node("list", ordered: true, [
                node("item", [para(text("Check the file opens and count its pages before changing anything."))]),
                node("item", [para(text("For forms, list the field names first, then fill them in one pass."))]),
                node("item", [para(text("Merge or split with "), node("code", text: "qpdf"), text("; never re-render pages as images."))]),
            ]),
            para(text("See "), node("link", url: "reference/fields.md", [text("the field reference")]), text(" for checkbox and date formats.")),
        ])]
        let triage = """
        # Triage

        Sort each new report by area and severity, then draft the first reply.
        """
        func toolRow(_ id: String, _ title: String, _ use: ChatSkillUse) -> ChatRow {
            ChatRow(id: id, role: "system", kind: "tool", body: "",
                    tool: ChatTool(id: "call-" + id, kind: "read", status: "completed", title: title), skill_uses: [use])
        }
        let rows = [
            ChatRow(id: "skill-ask", role: "user", body: "Fill in the vendor form and sort this morning's bug reports."),
            toolRow("skill-1", "Read ~/.verde/companions/juniper/skills/triage/SKILL.md",
                    ChatSkillUse(name: "triage", path: "/home/me/.verde/companions/juniper/skills/triage/SKILL.md",
                                 companion_id: "juniper", open: "companion")),
            toolRow("skill-2", "Read ~/.claude/skills/pdf-tools/SKILL.md",
                    ChatSkillUse(name: "pdf-tools", path: "/home/me/.claude/skills/pdf-tools/SKILL.md", open: "file")),
            toolRow("skill-3", "Read ~/.verde/companions/fern/skills/private-notes/SKILL.md",
                    ChatSkillUse(name: "private-notes", open: "none")),
            ChatRow(id: "skill-done", role: "assistant", author: "Claude",
                    body: "The vendor form is filled in and saved next to the original. Three reports sorted: one S2 for iOS, two S3."),
        ]
        let full = CompanionSkillsView(companion_id: "juniper", loaded: true, supported: true,
                                       skills: [CompanionSkill(name: "triage", description: "Sorts new bug reports by area and severity.",
                                                               path: "skills/triage", fingerprint: "fp-triage")],
                                       total: 1, opened: CompanionOpenedSkill(name: "triage", path: "skills/triage", content: triage,
                                                                              fingerprint: "fp-triage"))
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Lightning")], active: "alpha")))
        var core: ChatCore?
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            let made = ChatCore(saved)
            made.extraRows = rows
            made.skillText = pdfSkill
            made.markdownNodes = [pdfSkill: pdfNodes]
            made.companionSkills = full
            core = made
            return CoreHost(core: made, store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("device ready", timeout: 60) { hosts.rows.first?.view?.phase == "ready" }
        let store = try XCTUnwrap(hosts.session("alpha")?.store)
        let fake = try XCTUnwrap(core)
        store.apply(["companion": Data(#"{"api_version":1,"revision":"1","data":{"supported":true,"can_edit":true}}"#.utf8),
                     "companion_skills": try encoded(CompanionSkillsQuery(api_version: 1, revision: "1", data: full, error: nil))],
                    notifications: [])
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())
        let chat = HostRoute(host: "alpha", route: .thread(workspace: chatWS, thread: chatThread))
        let schemes: [(String, AppearanceMode, UIUserInterfaceStyle)] = [("light", .light, .light), ("dark", .dark, .dark)]
        for (size, frame) in sizes {
            for (scheme, mode, style) in schemes {
                appearance.mode = mode
                fake.skillCode = nil
                let companion = CompanionModel(browse: browse)
                let voice = CompanionVoice()
                let navigation = AppNavigation()
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: frame)
                window.windowLevel = .alert + 1
                window.overrideUserInterfaceStyle = style
                window.rootViewController = UIHostingController(rootView: RootView(
                    hosts: hosts, browse: browse, push: push, companion: companion, companionVoice: voice,
                    live: LiveVoice(companion: companion, speech: voice), navigation: navigation))
                window.makeKeyAndVisible()
                try await waitUntil("companion roster", timeout: 60) { companion.active != nil }
                try await Task.sleep(for: .seconds(1))
                navigation.path = [chat]
                let prefix = "\(size)-\(scheme)-skill-chips-"
                func capture(_ name: String) async throws {
                    try await Task.sleep(for: .seconds(1.5))
                    try snap(window, URL(fileURLWithPath: dir).appendingPathComponent(prefix + name + ".png"))
                }
                func tap(_ label: String) async throws {
                    var found: NSObject?
                    try await waitUntil(label, timeout: 60) {
                        found = element(in: window) { $0.accessibilityLabel == label }
                        return found != nil
                    }
                    XCTAssertTrue(try XCTUnwrap(found, label).accessibilityActivate(), label)
                }
                try await waitUntil("chips shown", timeout: 60) {
                    element(in: window) { $0.accessibilityLabel == "Using skill: private-notes" } != nil
                }
                try await capture("chat")

                try await tap("Open skill pdf-tools")
                try await waitUntil("skill sheet", timeout: 60) { sheets(window) == 1 }
                try await waitUntil("skill text", timeout: 60) { element(in: window) { $0.accessibilityLabel == "Show source" } != nil }
                try await capture("viewer")
                try await tap("Show source")
                try await capture("viewer-source")
                try await tap("Done")
                try await waitUntil("skill sheet closed", timeout: 60) { sheets(window) == 0 }

                fake.skillCode = "timeout"
                try await tap("Open skill pdf-tools")
                try await waitUntil("retry offered", timeout: 60) { element(in: window) { $0.accessibilityLabel == "Retry" } != nil }
                try await capture("viewer-error")
                try await tap("Done")
                try await waitUntil("error sheet closed", timeout: 60) { sheets(window) == 0 }
                fake.skillCode = nil

                try await tap("Open skill triage")
                try await waitUntil("companion's Skills tab", timeout: 60) {
                    sheets(window) == 1 && companion.skillsStates["alpha\njuniper"]?.selected == "triage"
                }
                try await capture("companion")

                window.isHidden = true
                window.rootViewController = nil
            }
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// The fixture host's chats with the orchestrating mark, all pinned so they're listed: "Rework the
    /// onboarding…" (a long title) and "Release prep" carry the core's label, "Web chat" none.
    /// Writes the chat list in light and dark.
    func testCaptureOrchestratingRows() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the orchestrating rows.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let screen = scene.coordinateSpace.bounds.size
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let schemes: [(String, AppearanceMode, UIUserInterfaceStyle)] = [("light", .light, .light), ("dark", .dark, .dark)]
        let appearance = AppearanceSettings.shared
        let savedMode = appearance.mode
        defer {
            CompanionModel.makeRPC = CompanionModel.liveRPC
            appearance.mode = savedMode
        }
        CompanionModel.makeRPC = { _, _ in OneCompanionRPC(name: "Juniper", threadID: "juniper-thread") }
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Lightning")], active: "alpha")))
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            CoreHost(core: OrchestratingCore(ChatCore(saved)), store: store, transport: NullTransport(),
                     storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        let browse = BrowseModel(hosts: hosts)
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("device ready", timeout: 10) { hosts.rows.first?.view?.phase == "ready" }
        let push = PushRegistry(config: PushConfig(relayURL: nil, environment: "sandbox"), storage: MemoryStorage(), system: QuietPush())
        for (scheme, mode, style) in schemes {
            appearance.mode = mode
            let companion = CompanionModel(browse: browse)
            let voice = CompanionVoice()
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: screen)
            window.windowLevel = .alert + 1
            window.overrideUserInterfaceStyle = style
            window.rootViewController = UIHostingController(rootView: RootView(
                hosts: hosts, browse: browse, push: push, companion: companion, companionVoice: voice,
                live: LiveVoice(companion: companion, speech: voice)))
            window.makeKeyAndVisible()
            try await Task.sleep(for: .seconds(4))
            try snap(window, URL(fileURLWithPath: dir).appendingPathComponent("\(device)-\(scheme)-orchestrating-list.png"))
            window.isHidden = true
            window.rootViewController = nil
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// `ChatCore` with the K-09 workspace's chats retitled and two of them orchestrating.
    private final class OrchestratingCore: HostCore {
        let base: ChatCore
        init(_ base: ChatCore) { self.base = base }
        func handle(_ event: Data) throws -> Data { try base.handle(event) }
        func close() { base.close() }
        func query(_ selector: String) throws -> Data {
            guard selector == "workspaces" else { return try base.query(selector) }
            var live = K09.workspacesLive
            guard var view = live.data, var workspace = view.items.first,
                  let index = workspace.threads.firstIndex(where: { $0.thread_id == "layout-thread" }) else { return try encoded(live) }
            var long = workspace.threads[index]
            long.title = "Rework the onboarding flow so new people land in their first workspace with a sample chat open"
            long.orchestrating_label = "Orchestrating: 2 chats working"
            workspace.threads[index] = long
            var short = long
            short.thread_id = "release-thread"
            short.title = "Release prep"
            short.orchestrating_label = "Orchestrating: 1 chat working"
            workspace.threads.append(short)
            // The fixture's chats are idle with no recent activity, so only pinned ones are listed.
            for (order, id) in ["release-thread", "layout-thread", "web-thread-fixture"].enumerated() {
                guard let at = workspace.threads.firstIndex(where: { $0.thread_id == id }) else { continue }
                workspace.threads[at].pinned = true
                workspace.threads[at].pinned_at_ms = Int64(order + 1)
            }
            view.items[0] = workspace
            live.data = view
            return try encoded(live)
        }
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

    /// An ordinary chat's top bar and the companion's own, opened from it, with a short and a 32-byte
    /// companion name, in light and dark: iPhone, and on iPad with the list shown, hidden with Back,
    /// and hidden with the chat opened straight from the list (no Back). Also the companion switcher
    /// opened from the companion's bar. Uses only APIs older builds have, so the same test gives before
    /// and after shots. Files are `<layout>-<scheme>-<name>-{chat,companion,switcher}.png`.
    func testCaptureChatAndCompanionHeaders() async throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_NAV_SHOTS"], !dir.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_VERDE_NAV_SHOTS to a folder to capture the chat and companion headers.")
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let screen = scene.coordinateSpace.bounds.size
        let workspace = HostRoute(host: "alpha", route: .workspace("fixture-ws"))
        let chat = HostRoute(host: "alpha", route: .thread(workspace: "fixture-ws", thread: "layout-thread"))
        // (name, list hidden, path under the chat)
        let layouts: [(String, Bool, [HostRoute])] = UIDevice.current.userInterfaceIdiom == .pad
            ? [("ipad-list", false, []), ("ipad-hidden-back", true, [workspace]), ("ipad-hidden-direct", true, [])]
            : [("iphone", false, [workspace])]
        let names = [("short", "Juniper"), ("long", "Maximilian Featherstonehaugh III")]
        let schemes: [(String, AppearanceMode, UIUserInterfaceStyle)] = [("light", .light, .light), ("dark", .dark, .dark)]
        let appearance = AppearanceSettings.shared
        let savedMode = appearance.mode
        defer {
            CompanionModel.makeRPC = CompanionModel.liveRPC
            appearance.mode = savedMode
            UserDefaults.standard.removeObject(forKey: "layout.sidebar.collapsed")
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
        for (layout, hidden, under) in layouts {
            UserDefaults.standard.set(hidden, forKey: "layout.sidebar.collapsed")
            for (nameKey, name) in names {
                // The companion's own chat is another one, so the shown chat is an ordinary chat.
                CompanionModel.makeRPC = { _, _ in OneCompanionRPC(name: name, threadID: "juniper-thread") }
                for (scheme, mode, style) in schemes {
                    appearance.mode = mode
                    let companion = CompanionModel(browse: browse)
                    let voice = CompanionVoice()
                    let navigation = AppNavigation()
                    let window = UIWindow(windowScene: scene)
                    window.frame = CGRect(origin: .zero, size: screen)
                    window.windowLevel = .alert + 1
                    window.overrideUserInterfaceStyle = style
                    window.rootViewController = UIHostingController(rootView: RootView(
                        hosts: hosts, browse: browse, push: push, companion: companion, companionVoice: voice,
                        live: LiveVoice(companion: companion, speech: voice), navigation: navigation))
                    window.makeKeyAndVisible()
                    try await waitUntil("companion roster", timeout: 30) { companion.active != nil }
                    try await Task.sleep(for: .seconds(1.5))
                    navigation.path = under + [chat]
                    try await Task.sleep(for: .seconds(3))
                    let prefix = URL(fileURLWithPath: dir).appendingPathComponent("\(layout)-\(scheme)-\(nameKey)-").path
                    try snap(window, URL(fileURLWithPath: prefix + "chat.png"))
                    navigation.openCompanion(host: "alpha")
                    try await waitUntil("companion screen", timeout: 10) { navigation.companionOnTop }
                    // The path changes before the push finishes; a busy simulator takes a few seconds.
                    try await Task.sleep(for: .seconds(5))
                    try snap(window, URL(fileURLWithPath: prefix + "companion.png"))
                    if nameKey == "short" {
                        // Identifiers don't reach in-process accessibility; the trigger is the one with this hint.
                        let trigger = accessible(in: window) { $0.accessibilityHint == "Switch companion or add a new one." }
                        if trigger?.accessibilityActivate() == true {
                            try await Task.sleep(for: .seconds(2))
                            try snap(window, URL(fileURLWithPath: prefix + "switcher.png"))
                            window.rootViewController?.dismiss(animated: false)
                        } else {
                            print("header shots: no switcher trigger in \(layout)-\(scheme)")
                        }
                    }
                    window.isHidden = true
                    window.rootViewController = nil
                }
            }
        }
        await hosts.close()
        FocusClaim.owner = nil
    }

    /// The first accessibility element under `root` that `match` accepts, with the tree on for the search.
    private func accessible(in root: NSObject, _ match: (NSObject) -> Bool) -> NSObject? {
        setAccessibilityAutomation(true)
        defer { setAccessibilityAutomation(false) }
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
