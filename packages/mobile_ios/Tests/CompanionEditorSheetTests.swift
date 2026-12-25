import SwiftUI
import XCTest
@testable import VerdeApp

/// The Memory and Skills editors as sheets: a swipe can't close them while they hold a changed draft.
@MainActor
final class CompanionEditorSheetTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.rootViewController?.dismiss(animated: false)
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        try await super.tearDown()
    }

    /// Presents `editor` as a sheet, as the Companions screen does, and returns the presented controller.
    private func present(_ editor: some View) async throws -> UIViewController {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No window scene in the test host.")
        }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) { editor })
        window.makeKeyAndVisible()
        self.window = window
        let start = Date()
        var appeared: TimeInterval?
        func presented() -> Bool {
            guard let sheet = window.rootViewController?.presentedViewController else { return false }
            if appeared == nil { appeared = Date().timeIntervalSince(start) }
            return !sheet.isBeingPresented
        }
        try await waitUntil("editor sheet", timeout: 10) { presented() }
        if !presented() {
            // Already failed: says whether the sheet never came, came late, or is stuck on its way up.
            let first = appeared.map { String(format: "first seen after %.1f s", $0) } ?? "never seen"
            print("editor sheet: \(first); \(diagnosis(window, scene))")
            let until = Date().addingTimeInterval(5)
            while !presented() && Date() < until { try await Task.sleep(nanoseconds: 50_000_000) }
            print("editor sheet: \(presented() ? "up" : "still not up") after up to 5 s more; \(diagnosis(window, scene))")
        }
        return try XCTUnwrap(window.rootViewController?.presentedViewController)
    }

    /// The presentation as UIKit holds it, its running animations, and every window in the scene (one
    /// left by an earlier test shows here).
    private func diagnosis(_ window: UIWindow, _ scene: UIWindowScene) -> String {
        var parts = ["scene \(scene.activationState.rawValue)", "animations enabled \(UIView.areAnimationsEnabled)"]
        if let sheet = window.rootViewController?.presentedViewController {
            parts.append("sheet \(String(describing: type(of: sheet)).prefix(60)) being presented \(sheet.isBeingPresented) dismissed \(sheet.isBeingDismissed)")
            var moving: [String] = []
            var view = sheet.viewIfLoaded
            parts.append("in window \(view?.window === window)")
            while let next = view {
                if let keys = next.layer.animationKeys(), !keys.isEmpty {
                    moving.append("\(String(describing: type(of: next)).prefix(40)) \(keys) at \(next.layer.presentation()?.frame ?? .null) to \(next.layer.frame)")
                }
                view = next.superview
            }
            parts.append("animating \(moving)")
        } else {
            parts.append("no sheet")
        }
        let transition = window.rootViewController?.transitionCoordinator ?? window.rootViewController?.presentedViewController?.transitionCoordinator
        parts.append(transition.map { "transition \($0.percentComplete) of \($0.transitionDuration) s, animated \($0.isAnimated), interactive \($0.isInteractive), cancelled \($0.isCancelled)" } ?? "no transition")
        let windows = scene.windows.map { other in
            "\(String(describing: type(of: other)).prefix(40))@\(other.windowLevel.rawValue)\(other === window ? " this test's" : "")"
                + "\(other.isHidden ? " hidden" : "")\(other.isKeyWindow ? " key" : "")"
                + "\(other.rootViewController?.presentedViewController == nil ? "" : " presenting")"
        }
        parts.append("windows \(windows)")
        return parts.joined(separator: ", ")
    }

    func testMemoryEditorCanOnlyBeSwipedAwayWithoutChanges() async throws {
        let draft = CompanionMemoryDraft(file: CompanionMemoryFile(file: "soul", title: "Soul", body: "calm", fingerprint: "s1"),
                                         write: { _, _ in "memory_conflict" }, refresh: { nil }, current: { nil })
        let sheet = try await present(CompanionMemoryEditor(draft: draft))
        try await waitUntil("unchanged: swipe closes", timeout: 10) { !sheet.isModalInPresentation }
        draft.text = "calm and kind"
        try await waitUntil("changed: swipe is refused", timeout: 10) { sheet.isModalInPresentation }
        _ = await draft.save()
        XCTAssertTrue(draft.conflict)
        try await waitUntil("refused save: still kept", timeout: 10) { sheet.isModalInPresentation }
        draft.text = "calm"
        try await waitUntil("back to the original: swipe closes", timeout: 10) { !sheet.isModalInPresentation }
    }

    func testSkillEditorCanOnlyBeSwipedAwayWithoutChanges() async throws {
        let opened = CompanionOpenedSkill(name: "triage", content: "one", fingerprint: "fp1")
        let view = CompanionSkillsView(companion_id: "m", loaded: true, supported: true, opened: opened)
        let state = CompanionSkillsState(companionID: "m", step: .milliseconds(5), patience: .seconds(2),
                                         perform: { _, _ in nil }, read: { view })
        await state.select("triage")
        state.edit(opened)
        XCTAssertTrue(state.editing)
        let sheet = try await present(CompanionSkillEditor(state: state))
        try await waitUntil("unchanged: swipe closes", timeout: 10) { !sheet.isModalInPresentation }
        state.setText("one and two")
        try await waitUntil("changed: swipe is refused", timeout: 10) { sheet.isModalInPresentation }
        state.setText("one")
        try await waitUntil("back to the original: swipe closes", timeout: 10) { !sheet.isModalInPresentation }
    }
}
