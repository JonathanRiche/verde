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

        // Check the persisted fixture against the actual catalog before mounting the list.
        let saved = ChatReview.read(try XCTUnwrap(defaults.data(forKey: ChatReview.key)))
        let merged = mergeChatList(deviceSlices(harness.browse), filter: ChatListFilter(), recentLimit: .max, review: saved)
        let finished = FinishedChats(merged.recent, review: saved)
        XCTAssertEqual(finished.pending.count, 2, "Fixture IDs must match both settled chats")

        var mountedCount: Int?
        var activate: (() -> Void)?
        var actions = ChatListActions(open: { _ in XCTFail("The count opened a chat") },
                                      settings: {}, manageDevices: {}, pair: {})
        actions.reviewCountAppeared = { count, action in
            mountedCount = count
            activate = action
        }
        let root = UIHostingController(rootView: NavigationStack {
            ChatListView(browse: harness.browse, filter: .constant(ChatListFilter()), query: .constant(""),
                         searching: .constant(false), selected: nil, actions: actions)
        }.defaultAppStorage(defaults).presentationAccessibilityRoot())
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            activate = nil
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        // Capture the exact action supplied to the count button only once SwiftUI has
        // mounted it in the collapsed Done row. Never set the presentation state directly.
        try await waitUntil("mounted review count in the chat list") {
            root.viewIfLoaded?.window === window && mountedCount != nil
        }
        guard let activate else { return } // waitUntil already failed if the button never appeared.
        XCTAssertEqual(mountedCount, 2)
        XCTAssertNil(root.presentedViewController)
        activate()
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
}
