import XCTest
@testable import VerdeApp

/// "Show Companions shortcuts" and where the companion entry points appear.
final class CompanionEntryPointTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "companion-entry-tests-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testShortcutsAreOnByDefault() {
        XCTAssertTrue(CompanionLookPrefs.showEntryPointsDefault)
        XCTAssertEqual(CompanionLookPrefs.showEntryPointsKey, "companions.show_companion_entry_points")
        XCTAssertTrue(companionShortcutsEnabled(defaults), "never set means on")
        defaults.set(false, forKey: CompanionLookPrefs.showEntryPointsKey)
        XCTAssertFalse(companionShortcutsEnabled(defaults))
        defaults.set(true, forKey: CompanionLookPrefs.showEntryPointsKey)
        XCTAssertTrue(companionShortcutsEnabled(defaults))
    }

    func testRowShowsEvenWithZeroCompanionsAndCardOnlyThen() {
        XCTAssertEqual(companionEntryVisibility(showShortcuts: true, available: true, companionCount: 0),
                       CompanionEntryVisibility(listRow: true, homeCard: true, tab: true))
        XCTAssertEqual(companionEntryVisibility(showShortcuts: true, available: true, companionCount: 2),
                       CompanionEntryVisibility(listRow: true, homeCard: false, tab: true))
        XCTAssertEqual(companionEntryVisibility(showShortcuts: true, available: true, companionCount: nil),
                       CompanionEntryVisibility(listRow: true, homeCard: false, tab: true), "no card before the list has loaded")
    }

    func testPrefOffHidesTabAndCardButKeepsTheDrawerRow() {
        XCTAssertEqual(companionEntryVisibility(showShortcuts: false, available: true, companionCount: 0),
                       CompanionEntryVisibility(listRow: true, homeCard: false, tab: false), "R2.3: the drawer row and bubble remain")
        XCTAssertEqual(companionEntryVisibility(showShortcuts: true, available: false, companionCount: 0),
                       CompanionEntryVisibility(listRow: false, homeCard: false, tab: false))
    }

    func testNoBubbleOverTheCompanionsTab() {
        XCTAssertFalse(floatingBubbleAllowed(tab: .companions, pathDepth: 0))
        XCTAssertTrue(floatingBubbleAllowed(tab: .home, pathDepth: 0))
        XCTAssertEqual(drawerFooterDestination(tab: .companions, route: nil), .companions)
    }

    func testCompanionsWorkspaceIsListedOnce() {
        func ws(_ id: String) -> Workspace { Workspace(workspace_id: id, label: id, path: "/" + id, open: true, panes: [], threads: []) }
        let items = [ws("verde-companions"), ws("app")]
        XCTAssertEqual(workspacesBesideCompanionRow(items, rowShown: true).map(\.workspace_id), ["app"])
        XCTAssertEqual(workspacesBesideCompanionRow(items, rowShown: false).map(\.workspace_id), ["app"],
                       "R3: never listed as a workspace, row or not")
        XCTAssertEqual(listedWorkspaces(items).map(\.workspace_id), ["app"])
        XCTAssertEqual(dedupedWorkspaces(items).map(\.workspace_id), ["app"])
        XCTAssertEqual(switcherWorkspaces(items).map(\.workspace_id), ["app"])
    }

    func testRowText() {
        XCTAssertEqual(companionRowSubtitle(names: nil), "Your companions")
        XCTAssertEqual(companionRowSubtitle(names: []), "Create your first companion")
        XCTAssertEqual(companionRowSubtitle(names: ["Juniper"]), "Juniper")
        XCTAssertEqual(companionRowSubtitle(names: ["Juniper", "Otto"]), "Juniper and Otto")
        XCTAssertEqual(companionRowSubtitle(names: ["Juniper", "Otto", "Kai", "Pip"]), "Juniper, Otto +2")
        XCTAssertEqual(companionRowAccessibilityLabel(names: ["Juniper"], needsYou: 3), "Companions, Juniper, 3 need you")
        XCTAssertEqual(companionRowAccessibilityLabel(names: [], needsYou: 0), "Companions, Create your first companion")
    }
}
