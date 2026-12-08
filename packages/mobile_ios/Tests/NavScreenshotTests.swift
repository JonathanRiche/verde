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

    private func snap(_ window: UIWindow, _ url: URL) throws {
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        try XCTUnwrap(image.pngData()).write(to: url)
    }
}
