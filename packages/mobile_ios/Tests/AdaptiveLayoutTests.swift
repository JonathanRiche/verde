import XCTest
@testable import VerdeApp

final class AdaptiveLayoutTests: XCTestCase {
    private func panes(_ width: CGFloat, collapsed: Bool = false) -> AdaptivePanes {
        AdaptivePanes(width: width, sidebarCollapsed: collapsed)
    }

    /// The same window-width breakpoints as Android's AdaptiveLayout: 600, 700, 1000.
    func testWidthThresholds() {
        XCTAssertEqual(AdaptiveTier(width: 0), .phone)
        XCTAssertEqual(AdaptiveTier(width: 430), .phone)
        XCTAssertEqual(AdaptiveTier(width: 599.5), .phone)
        XCTAssertEqual(AdaptiveTier(width: 600), .single)
        XCTAssertEqual(AdaptiveTier(width: 699.5), .single)
        XCTAssertEqual(AdaptiveTier(width: 700), .split)
        XCTAssertEqual(AdaptiveTier(width: 999.5), .split)
        XCTAssertEqual(AdaptiveTier(width: 1000), .triple)
        XCTAssertEqual(AdaptiveTier(width: 1400), .triple)
    }

    func testTierCapabilities() {
        XCTAssertFalse(AdaptiveTier.phone.wide)
        XCTAssertFalse(AdaptiveTier.phone.docked)
        XCTAssertTrue(AdaptiveTier.single.wide)
        XCTAssertFalse(AdaptiveTier.single.docked)
        XCTAssertTrue(AdaptiveTier.split.docked)
        XCTAssertTrue(AdaptiveTier.triple.docked)
    }

    /// Below 700 nothing moves: the content (the list, then what it opens) fills the window.
    func testNarrowWindowsHaveNoPanes() {
        for width: CGFloat in [320, 430, 599, 600, 699] {
            let layout = panes(width)
            XCTAssertFalse(layout.showsChats)
            XCTAssertEqual(layout.contentLeading, 0)
        }
    }

    func testListColumnAndCollapse() {
        let open = panes(800)
        XCTAssertTrue(open.showsChats)
        XCTAssertEqual(open.contentLeading, AdaptivePanes.sidebarWidth)
        let hidden = panes(800, collapsed: true)
        XCTAssertFalse(hidden.showsChats)
        XCTAssertEqual(hidden.contentLeading, 0, "Collapsing reclaims the sidebar's entire width (no residual rail)")
        XCTAssertEqual(sidebarToggleLabel(visible: true), "Hide sidebar")
        XCTAssertEqual(sidebarToggleLabel(visible: false), "Show sidebar")
        XCTAssertEqual(sidebarToggleIdentifier(visible: true), "sidebar-hide")
        XCTAssertEqual(sidebarToggleIdentifier(visible: false), "sidebar-show")
    }

    /// The companion is content, never a pane: at every width the list column follows only the
    /// tier and the user's collapse, and the content runs to the window's trailing edge.
    func testCompanionTakesNoPaneAtAnyWidth() {
        for width in stride(from: CGFloat(320), through: 1600, by: 20) {
            for collapsed in [false, true] {
                let layout = panes(width, collapsed: collapsed)
                XCTAssertEqual(layout.showsChats, layout.tier.docked && !collapsed, "width \(width)")
                XCTAssertEqual(layout.contentLeading, layout.showsChats ? AdaptivePanes.sidebarWidth : 0, "width \(width)")
            }
        }
    }

    func testListsKeepTheReadableColumn() {
        XCTAssertNil(readableListMargin(402), "Phones keep the list's own margins")
        XCTAssertNil(readableListMargin(534))
        XCTAssertEqual(readableListMargin(834), 57)
    }

    func testSidebarGrowsWithTextSize() {
        XCTAssertEqual(adaptiveSidebarWidth(.large, window: 834), 300)
        XCTAssertEqual(adaptiveSidebarWidth(.accessibility3, window: 834), 380)
        XCTAssertEqual(adaptiveSidebarWidth(.accessibility3, window: 700), 322)
        XCTAssertEqual(panes(834).contentLeading, 300)
        XCTAssertEqual(AdaptivePanes(width: 834, sidebarCollapsed: false, sidebarWidth: 380).contentLeading, 380)
    }

    func testAListTheUserHidStaysHidden() {
        XCTAssertTrue(panes(1200).showsChats)
        XCTAssertFalse(panes(800, collapsed: true).showsChats)
    }

    func testListOpensReplaceBesideItAndPushOnOneStack() {
        let a = BrowseRoute.thread(workspace: "w", thread: "a")
        let b = BrowseRoute.thread(workspace: "w", thread: "b")
        XCTAssertEqual(adaptivePath([a], opening: b, docked: true), [b])
        XCTAssertEqual(adaptivePath([a], opening: b, docked: false), [a, b])
        XCTAssertEqual(adaptivePath([], opening: b, docked: false), [b])
    }

    func testProseIsCappedAndDiffsAndToolsGoWider() {
        let row = ChatRow(id: "1", role: "assistant", author: "", body: "text")
        for tier in [AdaptiveTier.single, .split, .triple] {
            XCTAssertEqual(transcriptRowCap(.message(row), tier: tier), transcriptTextWidth)
            XCTAssertEqual(transcriptRowCap(.think(row), tier: tier), transcriptTextWidth)
            XCTAssertEqual(transcriptRowCap(.notice(row), tier: tier), transcriptTextWidth)
            XCTAssertNil(transcriptRowCap(.diff(row), tier: tier))
            XCTAssertEqual(transcriptRowCap(.tool(row), tier: tier), transcriptTextWidth)
            XCTAssertEqual(transcriptRowCap(.toolGroup([row], subagent: false), tier: tier), transcriptTextWidth)
        }
        XCTAssertNil(transcriptRowCap(.message(row), tier: .phone), "Phones are unchanged")
    }
}
