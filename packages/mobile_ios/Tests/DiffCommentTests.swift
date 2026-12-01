import XCTest
@testable import VerdeApp

/// Changes-view Comment: picks, hunk ranges, target chat, the selector and the draft-only
/// hand-off (mirrors Android's DiffCommentTest). Synthetic rows only.
@MainActor
final class DiffCommentTests: XCTestCase {
    private func row(_ kind: String, _ raw: String, _ old: UInt64?, _ new: UInt64?) -> DiffRow {
        DiffRow(kind: kind, raw: raw, text: raw, oldLine: old, newLine: new, words: [], syntax: [])
    }
    private var hunk: [DiffRow] { [
        row("context", "keep", 10, 12), row("delete", "old value", 11, nil),
        row("add", "new value", nil, 13), row("add", "more", nil, 14), row("meta", "\\ No newline at end of file", nil, nil),
    ] }

    override func tearDown() async throws {
        CommentHandoff.clear()
    }

    func testPicksQuoteUnifiedLinesAndBothSides() throws {
        let pick = try XCTUnwrap(diffPick(hunk, range: 1...5))
        XCTAssertEqual(pick.snippet, " keep\n-old value\n+new value\n+more")
        XCTAssertEqual(pick.oldFirst, 10); XCTAssertEqual(pick.oldLast, 11)
        XCTAssertEqual(pick.newFirst, 12); XCTAssertEqual(pick.newLast, 14)
        let deletion = try XCTUnwrap(diffPick(hunk, range: 2...2))
        XCTAssertEqual(deletion.snippet, "-old value")
        XCTAssertNil(deletion.newFirst)
        XCTAssertEqual(deletion.oldFirst, 11)
        XCTAssertNil(diffPick(hunk, range: 5...5))
        XCTAssertNil(diffPick([], range: 1...2))
    }

    func testHunkCommentsQuoteChangesWithThreeContextLines() {
        let context = (1...10).map { row("context", "c\($0)", UInt64($0), UInt64($0)) }
        let wide = DiffFileModel(binary: false, hunks: [
            DiffHunkModel(header: "@@ -1,2 +1,2 @@", rows: [row("context", "a", 1, 1), row("context", "b", 2, 2)]),
            DiffHunkModel(header: "@@ -1,21 +1,21 @@", rows: context + [row("add", "x", nil, 11)] + context),
        ], numberWidth: 2)
        XCTAssertNil(hunkCommentRange(wide, hunk: 0))
        // Second hunk starts at position 3; its change is its 11th row (position 13).
        XCTAssertEqual(hunkCommentRange(wide, hunk: 1), 10...16)
        XCTAssertNil(hunkCommentRange(wide, hunk: 2))
    }

    func testCommentsGoToTheTargetElseTheFirstAskTarget() {
        func t(_ id: String, _ at: Int64, open: Bool = true, archived: Bool = false) -> ThreadSummary {
            ThreadSummary(workspace_id: "ws", thread_id: id, title: id, provider: "codex", model: nil, cwd: nil,
                          open: open, archived: archived, last_activity_at_ms: at, status: "idle", history_bucket: "Today")
        }
        let threads = [t("old", 1, open: false), t("recent", 5), t("gone", 9, archived: true)]
        XCTAssertEqual(commentChat("old", threads: threads), "old")
        XCTAssertEqual(commentChat("gone", threads: threads), "recent")
        XCTAssertEqual(commentChat("missing", threads: threads), "recent")
        XCTAssertEqual(commentChat(nil, threads: threads), "recent")
        XCTAssertNil(commentChat(nil, threads: []))
    }

    func testHandoffAppendsLikeTheCoreFormatter() {
        XCTAssertEqual(appendDraftText("", "About"), "About")
        XCTAssertEqual(appendDraftText("Note", "About"), "Note\nAbout")
        XCTAssertEqual(appendDraftText("Note\n", "About"), "Note\nAbout")
        CommentHandoff.put(host: "h", workspace: "ws", thread: "t", text: "About a")
        CommentHandoff.put(host: "h", workspace: "ws", thread: "t", text: "About b")
        XCTAssertNil(CommentHandoff.take(host: "other", workspace: "ws", thread: "t"))
        XCTAssertEqual(CommentHandoff.take(host: "h", workspace: "ws", thread: "t"), "About a\nAbout b")
        XCTAssertNil(CommentHandoff.take(host: "h", workspace: "ws", thread: "t"))
    }

    func testSelectorCarriesThePickOwnersAndFilterAndOmitsAbsentSides() throws {
        let pick = try XCTUnwrap(diffPick(hunk, range: 2...2))
        let owners = [GitWorkspaceOwner(local_thread_id: "chat-a", title: "A", unclear: false),
                      GitWorkspaceOwner(local_thread_id: "chat-b", title: "B", unclear: true)]
        let selector = try XCTUnwrap(diffCommentSelector(DiffCommentRequest(path: "/w/proj/src/a.zig", projectPath: "/w/proj",
                                                                            pick: pick, filterThreadID: "chat-a", owners: owners)))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(selector.utf8)) as? [String: Any])
        XCTAssertEqual(json["utility"] as? String, "diff_comment")
        XCTAssertEqual(json["path"] as? String, "/w/proj/src/a.zig")
        XCTAssertEqual(json["project_path"] as? String, "/w/proj")
        XCTAssertEqual(json["old_first"] as? Int, 11)
        XCTAssertEqual(json["old_last"] as? Int, 11)
        XCTAssertNil(json["new_first"])
        XCTAssertNil(json["new_last"])
        XCTAssertEqual(json["snippet"] as? String, "-old value")
        XCTAssertEqual(json["filter_thread_id"] as? String, "chat-a")
        let sent = try XCTUnwrap(json["owners"] as? [[String: Any]])
        XCTAssertEqual(sent.map { $0["local_thread_id"] as? String }, ["chat-a", "chat-b"])
        XCTAssertEqual(sent.map { $0["unclear"] as? Bool }, [false, true])
        XCTAssertNil(sent.first?["title"])
    }
}
