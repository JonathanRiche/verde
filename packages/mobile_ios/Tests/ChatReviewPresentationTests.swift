import SwiftUI
import UIKit
import XCTest
@testable import VerdeApp

@MainActor
final class ChatReviewPresentationTests: XCTestCase {
    private var harness: ChatHarness?

    override func tearDown() async throws {
        await harness?.close()
        harness = nil
        try await super.tearDown()
    }

    func testCountPresentsBothReviewsAboveCollapsedDone() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let harness = ChatHarness()
        self.harness = harness
        try await harness.launch()
        try await waitUntil("fixture chats") {
            mergeChatList(deviceSlices(harness.browse), filter: ChatListFilter(), recentLimit: .max).recent.count == 2
        }

        let suite = "ChatReviewPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var review = ChatReview()
        review.observe(["layout-thread", "web-thread-fixture"].enumerated().map { index, thread in
            .init(id: ChatListID(host: "alpha", workspace: "fixture-ws", thread: thread),
                  activity: Int64(index + 1), state: .unread)
        })
        defaults.set(review.data, forKey: ChatReview.key)

        let root = UIHostingController(rootView: NavigationStack {
            ChatListView(browse: harness.browse, filter: .constant(ChatListFilter()), query: .constant(""),
                         searching: .constant(false), selected: nil,
                         actions: ChatListActions(open: { _ in XCTFail("The count opened a chat") },
                                                  settings: {}, manageDevices: {}, pair: {}))
        }.defaultAppStorage(defaults).presentationAccessibilityRoot())
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        try await waitUntil("review count button") {
            root.viewIfLoaded?.window === window && self.countButton(in: root.view) != nil
        }
        let count = try XCTUnwrap(countButton(in: root.view))
        XCTAssertNil(root.presentedViewController)
        XCTAssertTrue(count.accessibilityActivate())
        // The action can fire even if a lazy Section drops the presentation. Check the
        // actual sheet's window and rendered rows, independently of the SwiftUI binding.
        try await waitUntil("To review sheet with both chats") {
            guard let sheet = root.presentedViewController?.viewIfLoaded, sheet.window === window else { return false }
            return self.hasPickerRows(in: sheet)
        }
    }

    private func hasPickerRows(in view: UIView) -> Bool {
        if let list = view as? UICollectionView, list.visibleCells.count == 2 { return true }
        return view.subviews.contains { hasPickerRows(in: $0) }
    }

    /// SwiftUI buttons can be virtual accessibility elements inside a native list cell.
    private func countButton(in root: UIView) -> NSObject? {
        var visited = Set<ObjectIdentifier>()
        func find(_ node: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            if (node as? UIAccessibilityIdentification)?.accessibilityIdentifier == "review-count" { return node }
            if node.accessibilityTraits.contains(.button), node.accessibilityLabel == "2 to review" { return node }
            if let view = node as? UIView {
                for child in view.subviews {
                    if let match = find(child) { return match }
                }
            }
            for case let child as NSObject in node.accessibilityElements ?? [] {
                if let match = find(child) { return match }
            }
            let count = node.accessibilityElementCount()
            if count > 0 && count != NSNotFound {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject, let match = find(child) { return match }
                }
            }
            return nil
        }
        return find(root)
    }
}
