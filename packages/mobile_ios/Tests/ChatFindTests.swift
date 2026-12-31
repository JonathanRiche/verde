import SwiftUI
import XCTest
@testable import VerdeApp

final class ChatFindTests: XCTestCase {
    func testReturnAndShiftReturnStepInChronologicalDirections() {
        XCTAssertEqual(ChatFindDirection.enter(shift: false).rawValue, "older")
        XCTAssertEqual(ChatFindDirection.enter(shift: true).rawValue, "newer")
    }

    func testLocalSearchFiltersInternalRowsAndDiffMarkers() throws {
        var find = LocalChatFind()
        find.open()
        let rows = [
            ChatRow(id: "message", role: "assistant", body: "TARGET target\r\n\r\n<no_reply/>"),
            ChatRow(id: "hidden", role: "system", author: "__verde_snapshot", body: "target"),
            ChatRow(id: "prompt", role: "user", body: "[Verde] The user asked you to decide."),
            ChatRow(id: "tool", role: "system", body: "VERDE_DIFF_V2\nFILE\t11\t1\t0\t6\nsrc/a.swifttarget")
        ]
        find.update("no_reply", false, true)
        XCTAssertEqual(find.view(rows)?.total_occurrences, 0)
        find.update("no_reply", false, false)
        XCTAssertEqual(find.view([ChatRow(id: "prose", role: "assistant", body: "Return token:\nno_reply")])?.total_occurrences, 1)
        find.update("target", false, false)
        XCTAssertEqual(find.view(rows)?.matches.map(\.message_id), ["message"])
        XCTAssertEqual(find.view(rows)?.active_occurrence_index, 2)
        find.update("target", true, true)
        XCTAssertEqual(find.view(rows)?.matches.map(\.message_id), ["message", "tool"])
        find.step(.newer, rows: rows)
        XCTAssertEqual(find.view(rows)?.active_occurrence_index, 1)
        find.update("VERDE_DIFF_V2", true, true)
        XCTAssertEqual(find.view(rows)?.total_occurrences, 0)
        find.update("FILE", true, true)
        XCTAssertEqual(find.view(rows)?.total_occurrences, 0)
        find.update("decide", false, true)
        XCTAssertEqual(find.view(rows)?.total_occurrences, 0)
    }

    func testClosingForAppLockClearsQueryAndOptions() throws {
        var find = LocalChatFind()
        find.open()
        find.update("sample", true, true)
        find.close()
        XCTAssertNil(find.view([]))
        find.open()
        let reopened = try XCTUnwrap(find.view([]))
        XCTAssertEqual(reopened.query, "")
        XCTAssertFalse(reopened.case_sensitive)
        XCTAssertFalse(reopened.include_tools)
    }

    func testHighlightKeepsUtf16OffsetsAndCapsSpansPerMessage() {
        XCTAssertEqual(chatFindRanges("🙂 Ab ab", query: "ab", caseSensitive: false),
                       [NSRange(location: 3, length: 2), NSRange(location: 6, length: 2)])
        XCTAssertEqual(chatFindRanges("Ä", query: "ä", caseSensitive: false), [])
        let highlight = ChatFindHighlight(query: "x", caseSensitive: false, activeMatch: 2)
        let styled = highlight.apply(AttributedString(String(repeating: "x ", count: 70)))
        let backgrounds = styled.runs.compactMap { $0[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] }
        XCTAssertEqual(backgrounds.count, 64)
        XCTAssertNotEqual(backgrounds[0], backgrounds[1])
    }

    func testDetachedPageDecodesAndGroupedMatchResolvesToItsContainer() throws {
        let data = Data(#"{"has_older":true,"cursor":"b:10","loading":false,"has_newer":true,"newer_cursor":"f:19","detached_from_tail":true}"#.utf8)
        let page = try JSONDecoder().decode(ChatPage.self, from: data)
        XCTAssertTrue(page.detached_from_tail)
        XCTAssertTrue(page.has_newer)
        XCTAssertEqual(page.newer_cursor, "f:19")
        let item = TranscriptItem.toolGroup([
            ChatRow(id: "first", role: "system", body: "Input"),
            ChatRow(id: "target", role: "system", body: "Output")
        ], subagent: false)
        XCTAssertEqual(chatFindItemID("target", in: [item]), item.id)
        XCTAssertNil(chatFindItemID("missing", in: [item]))
    }
}
