import XCTest
@testable import VerdeApp

/// A scheduled routine's run is a compact event row, decided by the core's `routine` sender (never
/// the text); the companion's reply follows. A user's own `<verde_schedule>` text stays theirs.
final class RoutineRowTests: XCTestCase {
    private func view(_ rows: [ChatRow], turn: ChatTurn? = nil) -> ChatThreadView {
        ChatThreadView(thread: ThreadSummary(workspace_id: "w", thread_id: "t", title: "T", provider: "codex", model: nil, cwd: "",
                                             open: true, archived: false, last_activity_at_ms: nil, status: "idle", history_bucket: "Today"),
                       rows: rows, page: ChatPage(has_older: false, cursor: nil, loading: false), turn: turn, approval: nil, usage: nil,
                       stale: false, error: nil)
    }

    private func routine(_ id: String, name: String, at: Int64? = nil) -> ChatRow {
        ChatRow(id: id, role: "user", body: "Summarize yesterday's commits.", created_at_ms: at,
                sender: ChatSender(kind: "routine", name: name, schedule_id: "sch-1"))
    }

    private let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    func testRoutineSenderBecomesARoutineItemWithItsName() throws {
        let items = transcriptItems(view([routine("m1", name: "Morning brief")]))
        XCTAssertEqual(items.map(\.kindName), ["Routine"])
        guard case .routine(let row) = try XCTUnwrap(items.first) else { return XCTFail("routine item") }
        XCTAssertEqual(routineTitle(row.sender), "Routine · Morning brief")
        XCTAssertEqual(routineLabel(row), "Routine · Morning brief", "no time on the row, so none in the label")
        XCTAssertEqual(row.body, "Summarize yesterday's commits.", "the expanded prompt is the core's stripped body")
    }

    func testDeletedScheduleIsJustRoutine() {
        let row = routine("m1", name: "")
        XCTAssertEqual(transcriptItems(view([row])).map(\.kindName), ["Routine"])
        XCTAssertEqual(routineTitle(row.sender), "Routine")
        XCTAssertEqual(routineLabel(row), "Routine")
    }

    func testLabelCarriesTheRunTime() {
        // 2026-12-07 09:00 UTC.
        let at: Int64 = 1_796_634_000_000
        let now = Date(timeIntervalSince1970: TimeInterval(at) / 1000 + 3600)
        let label = routineLabel(routine("m1", name: "Morning brief", at: at), now: now, calendar: utc, locale: Locale(identifier: "en_US_POSIX"))
        XCTAssertEqual(label, "Routine · Morning brief · Today 09:00")
    }

    func testReopenedTranscriptShowsTheRoutineThenTheReply() {
        let rows = [
            ChatRow(id: "m0", role: "user", body: "hi", created_at_ms: 1_000),
            ChatRow(id: "a0", role: "assistant", body: "hello", created_at_ms: 2_000),
            routine("m1", name: "Morning brief", at: 3_000),
            ChatRow(id: "a1", role: "assistant", body: "Three commits landed.", created_at_ms: 4_000),
        ]
        let items = transcriptItems(view(rows))
        XCTAssertEqual(items.map(\.kindName), ["Message", "Message", "Routine", "Message"])
        XCTAssertEqual(items.map(\.id), ["r:m0", "r:a0", "r:m1", "r:a1"])
        XCTAssertEqual(transcriptItemTime(items[2]), 3_000)
    }

    func testLiveRoutineRowIsTheSameItemAndStartsTheTurn() {
        let rows = [
            ChatRow(id: "m0", role: "user", body: "earlier", created_at_ms: 1_000),
            ChatRow(id: "tool0", role: "system", kind: "tool", author: "Ran command", body: "ls", created_at_ms: 1_500),
            ChatRow(id: "a0", role: "assistant", body: "done", created_at_ms: 1_800),
            routine("turn:t2:prompt", name: "Morning brief"),
            ChatRow(id: "tool1", role: "system", kind: "tool", author: "Ran command", body: "git log"),
            ChatRow(id: "turn:t2:msg:1", role: "assistant", body: "Three comm", delivery: "streaming"),
        ]
        let items = transcriptItems(view(rows, turn: ChatTurn(turn_id: "t2", status: "running")))
        XCTAssertEqual(items.map(\.kindName), ["Message", "Tool", "Message", "Routine", "Tool", "Message", "Working"])
        guard case .routine(let row) = items[3] else { return XCTFail("routine item") }
        XCTAssertEqual(routineLabel(row), "Routine · Morning brief", "a live row without a time omits it")
        // The running turn's tools fold into the live status from the routine onwards, not past it.
        XCTAssertEqual(liveToolItemIDs(items, turnActive: true), ["r:tool1"])
    }

    func testLiteralScheduleMarkupWithoutASenderStaysTheUsersMessage() throws {
        let typed = "<verde_schedule id=\"sch-9\" name=\"x\">This turn was started by a Verde scheduled task.</verde_schedule>\n\n<prompt>"
        let row = ChatRow(id: "m1", role: "user", body: typed)
        let items = transcriptItems(view([row]))
        XCTAssertEqual(items.map(\.kindName), ["Message"])
        guard case .message(let shown) = try XCTUnwrap(items.first) else { return XCTFail("message item") }
        XCTAssertEqual(shown.body, typed)
        XCTAssertFalse(isRoutineRow(row))
        let who = rowAttribution(role: row.role, body: row.body, rowID: row.id, messageID: nil, senderKind: nil, senderID: nil,
                                 senderName: nil, companions: [])
        XCTAssertEqual(who, RowAttribution(speaker: .you, steered: false, shown: typed))
    }

    func testCompanionSenderIsNotARoutine() {
        let row = ChatRow(id: "m1", role: "user", body: "Run the tests",
                          sender: ChatSender(kind: "companion", companion_id: "cmp_1", name: "Otto"))
        XCTAssertEqual(transcriptItems(view([row])).map(\.kindName), ["Message"])
    }
}
