import XCTest
@testable import VerdeApp

final class AdaptiveLayoutTests: XCTestCase {
    private func panes(_ width: CGFloat, collapsed: Bool = false, moss: Bool = false) -> AdaptivePanes {
        AdaptivePanes(width: width, sidebarCollapsed: collapsed, mossOpen: moss)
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
        XCTAssertFalse(AdaptiveTier.split.companionPane, "Under 1000 the companion is a sheet")
        XCTAssertTrue(AdaptiveTier.triple.docked)
        XCTAssertTrue(AdaptiveTier.triple.companionPane)
    }

    /// Below 700 nothing moves: the content (the list, then what it opens) fills the window.
    func testNarrowWindowsHaveNoPanesEvenWithTheCompanionOpen() {
        for width: CGFloat in [320, 430, 599, 600, 699] {
            for moss in [false, true] {
                let layout = panes(width, moss: moss)
                XCTAssertFalse(layout.showsChats)
                XCTAssertFalse(layout.mossVisible)
                XCTAssertEqual(layout.contentLeading, 0)
                XCTAssertEqual(layout.contentTrailing, 0)
            }
        }
    }

    func testListColumnAndCollapse() {
        let open = panes(800)
        XCTAssertTrue(open.showsChats)
        XCTAssertEqual(open.contentLeading, AdaptivePanes.sidebarWidth)
        let hidden = panes(800, collapsed: true)
        XCTAssertFalse(hidden.showsChats)
        XCTAssertEqual(hidden.contentLeading, 0, "Diffs and terminals get the full width")
    }

    /// The product rule: without an explicit open, the companion gets no pane and no reserved space.
    func testCompanionNeverOpensItselfOrReservesSpace() {
        for width in stride(from: CGFloat(320), through: 1600, by: 20) {
            for collapsed in [false, true] {
                let layout = panes(width, collapsed: collapsed, moss: false)
                XCTAssertFalse(layout.mossVisible, "width \(width)")
                XCTAssertEqual(layout.contentTrailing, 0, "width \(width)")
                XCTAssertEqual(layout.showsChats, layout.tier.docked && !collapsed, "width \(width)")
            }
        }
    }

    /// 700–999: the companion is a sheet, so the list column never yields to it (Gemini #7).
    func testCompanionIsASheetBelowTheThirdPaneBreakpoint() {
        for width: CGFloat in [700, 834, 999] {
            let layout = panes(width, moss: true)
            XCTAssertFalse(layout.mossVisible, "width \(width)")
            XCTAssertTrue(layout.showsChats, "width \(width)")
            XCTAssertEqual(layout.contentTrailing, 0)
        }
    }

    /// From 1000 the companion is the third pane beside the list and the content, with no window
    /// where the tier says three panes but the list hides (the old 1020 vs 1080 conflict).
    func testThirdPaneFitsBesideTheListFromTheBreakpoint() {
        for width in stride(from: AdaptiveTier.tripleMinWidth, through: 1600, by: 10) {
            let layout = panes(width, moss: true)
            XCTAssertTrue(layout.showsChats, "width \(width)")
            XCTAssertTrue(layout.mossVisible, "width \(width)")
            XCTAssertGreaterThanOrEqual(width - layout.contentLeading - layout.contentTrailing, AdaptivePanes.contentMinWidth, "width \(width)")
            XCTAssertEqual(layout.mossLeading + layout.mossWidth, width, "width \(width)")
        }
        let wide = panes(1200, moss: true)
        XCTAssertEqual(wide.mossWidth, AdaptivePanes.mossPaneWidth)
        XCTAssertEqual(wide.contentLeading, AdaptivePanes.sidebarWidth)
        XCTAssertEqual(wide.contentTrailing, AdaptivePanes.mossPaneWidth)
        XCTAssertLessThanOrEqual(AdaptivePanes.sidebarWidth + AdaptivePanes.mossPaneWidth + AdaptivePanes.contentMinWidth, AdaptiveTier.tripleMinWidth)
    }

    func testThirdPaneNarrowsBeforeTheContentAtLargeText() {
        let layout = AdaptivePanes(width: 1000, sidebarCollapsed: false, mossOpen: true, sidebarWidth: 380, mossPaneWidth: 400)
        XCTAssertTrue(layout.showsChats)
        XCTAssertEqual(layout.mossWidth, AdaptivePanes.mossMinWidth, "1000 - 380 - 360 = 260, held at the minimum")
        XCTAssertEqual(layout.contentTrailing, AdaptivePanes.mossMinWidth)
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
        XCTAssertEqual(AdaptivePanes(width: 834, sidebarCollapsed: false, mossOpen: false, sidebarWidth: 380).contentLeading, 380)
    }

    func testClosingTheCompanionKeepsTheList() {
        XCTAssertEqual(panes(1200, moss: false), panes(1200))
        XCTAssertTrue(panes(1200, moss: false).showsChats)
        XCTAssertFalse(panes(800, collapsed: true, moss: false).showsChats, "A list the user hid stays hidden")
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
