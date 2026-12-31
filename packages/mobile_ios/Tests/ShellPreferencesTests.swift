import XCTest
@testable import VerdeApp

@MainActor
final class ShellPreferencesTests: XCTestCase {
    private let suite = "shell-preferences-tests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func testChoicesAreKeptAcrossLaunches() {
        let first = ShellPreferences(defaults: defaults)
        XCTAssertEqual(first.filterDevice, "")
        XCTAssertFalse(first.sidebarCollapsed)
        first.filterDevice = "alpha"
        first.filterWorkspaceHost = "beta"
        first.filterWorkspaceID = "w1"
        first.shortcutData = Data([1, 2])
        first.sidebarCollapsed = true
        let second = ShellPreferences(defaults: defaults)
        XCTAssertEqual(second.filterDevice, "alpha")
        XCTAssertEqual(second.filterWorkspaceHost, "beta")
        XCTAssertEqual(second.filterWorkspaceID, "w1")
        XCTAssertEqual(second.shortcutData, Data([1, 2]))
        XCTAssertTrue(second.sidebarCollapsed)
        // The names earlier versions stored them under.
        XCTAssertEqual(defaults.string(forKey: "chatList.device"), "alpha")
        XCTAssertEqual(defaults.string(forKey: "chatList.workspaceHost"), "beta")
        XCTAssertEqual(defaults.string(forKey: "chatList.workspaceID"), "w1")
        XCTAssertEqual(defaults.data(forKey: CompanionShortcuts.key), Data([1, 2]))
        XCTAssertTrue(defaults.bool(forKey: "layout.sidebar.collapsed"))
    }

    /// Storing something off the main thread never waits for it: the main thread may be waiting for that work.
    func testAChoiceStoredInTheBackgroundArrivesWithoutWaitingForTheMainThread() async throws {
        let preferences = ShellPreferences(defaults: defaults)
        let stored = DispatchSemaphore(value: 0), suite = self.suite
        DispatchQueue.global().async {
            UserDefaults(suiteName: suite)?.set("alpha", forKey: "chatList.device")
            stored.signal()
        }
        XCTAssertEqual(waitHere(stored), .success, "stored while the main thread waits")
        for _ in 0..<100 where preferences.filterDevice != "alpha" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(preferences.filterDevice, "alpha")
    }

    private func waitHere(_ semaphore: DispatchSemaphore) -> DispatchTimeoutResult { semaphore.wait(timeout: .now() + 5) }
}
