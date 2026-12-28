import XCTest
@testable import VerdeApp

/// The host refreshes the workspace whose Changes list is open: leaving that screen must always end it.
@MainActor
final class ChangesWatchTests: XCTestCase {
    func testLeavingChangesStopsTheWatchAfterTheScreenLetsGoOfItsModel() async throws {
        let log = EventLog()
        var model: ExplorerModel? = ExplorerModel(workspaceID: "w", send: { log.append($0) }, query: { _ in Data() })
        weak var released = model
        model?.openChanges()
        try await waitUntil("open") { log.all.count == 1 }
        guard case .workspace_changes_open? = log.all.first else { return XCTFail("not watching") }

        model?.closeChanges()
        model = nil
        try await waitUntil("close") { log.all.count == 2 }
        guard case .workspace_changes_close(let close)? = log.all.last else { return XCTFail("still watching") }
        XCTAssertEqual(close.workspace_id, "w")
        try await waitUntil("release") { released == nil }
    }
}
