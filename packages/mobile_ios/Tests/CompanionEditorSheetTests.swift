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
        try await waitUntil("editor sheet", timeout: 10) {
            window.rootViewController?.presentedViewController.map { !$0.isBeingPresented } ?? false
        }
        return try XCTUnwrap(window.rootViewController?.presentedViewController)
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
