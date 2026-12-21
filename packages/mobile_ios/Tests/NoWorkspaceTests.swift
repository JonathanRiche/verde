import XCTest
@testable import VerdeApp

/// New chat's "No workspace": always offered first; the host's general workspace is that row, not a project.
final class NoWorkspaceTests: XCTestCase {
    private func ws(_ id: String, _ label: String, rank: UInt32, open: Bool = true, none: Bool = false) -> Workspace {
        var made = Workspace(workspace_id: id, label: label, path: "/\(id)", open: open, panes: [], threads: [])
        made.recency_rank = rank
        made.no_workspace = none
        return made
    }
    private var projects: [Workspace] { [ws("verde", "verde", rank: 1), ws("mirage", "mirage", rank: 0), ws("old", "old", rank: 2, open: false)] }

    func testNoWorkspaceIsTheFirstChoiceAndTheHostsGeneralWorkspaceIsNotListedTwice() {
        let all = projects + [ws("9a1b", "No workspace", rank: 3, none: true), ws(companionsWorkspaceID, "Companions", rank: 4)]
        XCTAssertEqual(newChatWorkspaceChoices(all).map(\.id), [noWorkspaceID, "verde", "mirage"])
        XCTAssertEqual(newChatWorkspaceChoices(all).first?.label, "No workspace")
        XCTAssertEqual(newChatWorkspaceChoices([]).map(\.id), [noWorkspaceID])
    }

    func testTheStartingChoiceKeepsProjectsAndMapsTheGeneralWorkspaceToNoWorkspace() {
        let general = ws("9a1b", "No workspace", rank: 0, none: true)
        let all = projects + [general]
        XCTAssertEqual(newChatInitialWorkspace(all, requested: nil), "mirage")
        XCTAssertEqual(newChatInitialWorkspace(all, requested: "verde"), "verde")
        // A list scoped to "No workspace" (its real id) opens the sheet on that row.
        XCTAssertEqual(newChatInitialWorkspace(all, requested: general.workspace_id), noWorkspaceID)
        XCTAssertEqual(newChatInitialWorkspace(all, requested: noWorkspaceID), noWorkspaceID)
        XCTAssertEqual(newChatInitialWorkspace(all, requested: "old"), "mirage")
        XCTAssertEqual(newChatInitialWorkspace([], requested: nil), noWorkspaceID)
    }

    func testTheCoreFlagDecodes() throws {
        let flagged = try JSONDecoder().decode(Workspace.self, from: Data(#"{"workspace_id":"9a1b","label":"No workspace","path":"/w","open":true,"panes":[],"threads":[],"no_workspace":true}"#.utf8))
        XCTAssertTrue(flagged.no_workspace)
        let plain = try JSONDecoder().decode(Workspace.self, from: Data(#"{"workspace_id":"a","label":"a","path":"/a","open":true,"panes":[],"threads":[]}"#.utf8))
        XCTAssertFalse(plain.no_workspace)
    }
}
