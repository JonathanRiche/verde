import XCTest
@testable import VerdeApp

final class CompanionShortcutTests: XCTestCase {
    func testIdentityOrderCapacityAndRestore() {
        let home = CompanionIdentity(hostID: "a", companionID: "juniper")
        let remote = CompanionIdentity(hostID: "b", companionID: "juniper")
        let moss = CompanionIdentity(hostID: "a", companionID: "moss")
        let iris = CompanionIdentity(hostID: "b", companionID: "iris")
        var shortcuts = CompanionShortcuts()
        shortcuts.toggleFavorite(home)
        shortcuts.togglePin(remote)
        shortcuts.togglePin(moss)
        shortcuts.togglePin(iris)
        shortcuts.togglePin(home)
        shortcuts.showOnPhone = true
        XCTAssertEqual(shortcuts.ordered, [home, remote, moss])
        shortcuts = .read(shortcuts.data)
        XCTAssertEqual(shortcuts.favorite, home)
        XCTAssertTrue(shortcuts.showOnPhone)
        shortcuts.toggleFavorite(remote)
        XCTAssertEqual(shortcuts.ordered, [remote, moss])
        shortcuts.toggleFavorite(remote)
        XCTAssertNil(shortcuts.favorite)
        XCTAssertEqual(shortcuts.ordered, [moss])
    }
}
