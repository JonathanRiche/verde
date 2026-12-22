import SwiftUI
import UIKit
import XCTest
@testable import VerdeApp

/// The real Live voice provider editor rendered on screen with fixture providers (no host): the
/// voice list shows, a choice is sent on save, and the saved voice is selected again when the
/// editor is recreated, also when the desktop's list no longer has it. Set
/// `TEST_RUNNER_VERDE_PICKER_SHOTS=<dir>` to also write a PNG of each editor.
@MainActor
final class LiveVoicePickerViewTests: XCTestCase {
    private var window: UIWindow?

    /// SwiftUI builds its accessibility tree only for assistive clients: turn on automation like
    /// UI-test tools do (simulator test host only), so the test can find the picker and press Save.
    override class func setUp() {
        super.setUp()
        guard let lib = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let symbol = dlsym(lib, "_AXSSetAutomationEnabled") else { return }
        unsafeBitCast(symbol, to: (@convention(c) (Int32) -> Void).self)(1)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    /// Desktop with named voices and descriptions (`voice_options`).
    func testNamedVoiceList() async throws {
        let options = [LiveVoiceOption(id: "eve", name: "Eve", detail: "Female · energetic"),
                       LiveVoiceOption(id: "ara", name: "Ara", detail: "Female · warm"),
                       LiveVoiceOption(id: "rex", name: "Rex", detail: "Male · confident")]
        func provider(_ voice: String) -> LiveVoiceProvider {
            LiveVoiceProvider(id: "xai", label: "xAI Grok", protocolName: "openai_realtime", model: "grok-voice-3.0",
                              voice: voice, voices: options.map(\.id), voiceOptions: options)
        }
        try await checkChoice(provider: provider, saved: "ara", savedName: "Ara", pick: "Rex", pickID: "rex",
                              rows: ["Eve", "Ara", "Rex"], shot: "named")
        // A saved voice the desktop no longer lists stays selected, and saving leaves it alone.
        try await checkMissing(provider("my-custom-voice"), rows: ["Eve", "Ara", "Rex", "my-custom-voice"], shot: "named-missing")
    }

    /// Older desktop: bare voice ids only.
    func testPlainVoiceList() async throws {
        func provider(_ voice: String) -> LiveVoiceProvider {
            LiveVoiceProvider(id: "openai", label: "OpenAI", protocolName: "openai_realtime", model: "gpt-realtime",
                              voice: voice, voices: ["alloy", "ash", "coral"])
        }
        try await checkChoice(provider: provider, saved: "ash", savedName: "ash", pick: "coral", pickID: "coral",
                              rows: ["alloy", "ash", "coral"], shot: "plain")
        try await checkMissing(provider("verse"), rows: ["alloy", "ash", "coral", "verse"], shot: "plain-missing")
    }

    private func checkChoice(provider: (String) -> LiveVoiceProvider, saved: String, savedName: String,
                             pick: String, pickID: String, rows: [String], shot: String) async throws {
        var sent: [String?] = []
        try show(provider(saved)) { sent.append($0) }
        try await waitUntil("\(savedName) selected", timeout: 10) { self.voiceValue() == savedName }
        XCTAssertEqual(menuActions().map(\.title), rows, "the picker lists every voice")
        try snap(shot)

        let button = try XCTUnwrap(voiceButton(), "voice picker")
        let action = try XCTUnwrap(menuActions().first { $0.title == pick }, "\(pick) row")
        button.sendAction(action)
        try await waitUntil("\(pick) selected", timeout: 10) { self.voiceValue() == pick }

        try save()
        try await waitUntil("saved", timeout: 10) { !sent.isEmpty }
        XCTAssertEqual(sent, [pickID])

        // The desktop now reports the new voice: a fresh editor selects it.
        try show(provider(pickID)) { sent.append($0) }
        try await waitUntil("\(pick) selected after recreate", timeout: 10) { self.voiceValue() == pick }
    }

    private func checkMissing(_ provider: LiveVoiceProvider, rows: [String], shot: String) async throws {
        var sent: [String?] = []
        try show(provider) { sent.append($0) }
        try await waitUntil("\(provider.voice) selected", timeout: 10) { self.voiceValue() == provider.voice }
        XCTAssertEqual(menuActions().map(\.title), rows, "the saved voice stays listed")
        try snap(shot)
        try save()
        try await waitUntil("saved", timeout: 10) { !sent.isEmpty }
        XCTAssertEqual(sent, [nil], "an unchanged missing voice is not replaced")
    }

    // MARK: Hosting

    private func show(_ provider: LiveVoiceProvider, sent: @escaping (String?) -> Void) throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        window?.isHidden = true
        window?.rootViewController = nil
        let hosts = HostsModel(storage: MemoryStorage(), cache: nil, deviceLabel: "Test phone") { saved, store in
            CoreHost(core: ChatCore(saved), store: store, transport: NullTransport(), storage: MemoryStorage())
        }
        let editor = LiveProviderEditor(browse: BrowseModel(hosts: hosts), provider: provider, isDefault: true) { _, _, _, voice, _ in
            sent(voice)
            return nil
        }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: NavigationStack { editor })
        window.makeKeyAndVisible()
        self.window = window
    }

    private func save() throws {
        let button = try XCTUnwrap(element { $0.accessibilityLabel == "Save on desktop" }, "save button")
        XCTAssertTrue(button.accessibilityActivate())
    }

    /// The menu button SwiftUI makes for the picker; its label reads "Voice, <selected name>".
    private func voiceButton() -> UIButton? {
        element { $0 is UIButton && $0.accessibilityLabel?.hasPrefix("Voice, ") == true } as? UIButton
    }

    private func voiceValue() -> String? {
        voiceButton()?.accessibilityLabel.map { String($0.dropFirst("Voice, ".count)) }
    }

    /// The picker's rows, as the menu it opens.
    private func menuActions() -> [UIAction] {
        func flatten(_ items: [UIMenuElement]) -> [UIAction] {
            items.flatMap { item -> [UIAction] in
                if let menu = item as? UIMenu { return flatten(menu.children) }
                return (item as? UIAction).map { [$0] } ?? []
            }
        }
        return flatten(voiceButton()?.menu?.children ?? [])
    }

    /// Depth-first search of the window's accessibility tree.
    private func element(_ match: (NSObject) -> Bool) -> NSObject? {
        var stack: [NSObject] = window.map { [$0] } ?? []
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

    private func snap(_ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["VERDE_PICKER_SHOTS"], !dir.isEmpty, let window else { return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: dir).appendingPathComponent("live-voice-\(name).png"))
    }
}
