import XCTest
@testable import VerdeApp

/// A companion's exchange with another chat is one folded line, decided only by `crew_exchange`.
final class CrewExchangeTests: XCTestCase {
    private let crew = ChatRowCrewExchange(id: "t1", name: "Connections crew", thread_id: "crew-1")

    private func view(_ rows: [ChatRow], turn: ChatTurn? = nil) -> ChatThreadView {
        ChatThreadView(thread: ThreadSummary(workspace_id: "w", thread_id: "t", title: "Juniper", provider: "codex", model: nil, cwd: "",
                                             open: true, archived: false, last_activity_at_ms: nil, status: "idle", history_bucket: "Today"),
                       rows: rows, page: ChatPage(has_older: false, cursor: nil, loading: false), turn: turn, approval: nil, usage: nil,
                       stale: false, error: nil)
    }

    private func tool(_ id: String, _ exchange: ChatRowCrewExchange?) -> ChatRow {
        ChatRow(id: id, role: "system", kind: "tool", author: "Ran command", body: "git status", created_at_ms: 3_000, crew_exchange: exchange)
    }

    private func exchange(_ mark: ChatRowCrewExchange?) -> [ChatRow] {
        [ChatRow(id: "u1", role: "user", author: "Agent · Connections crew", body: "Which port?", created_at_ms: 2_000, crew_exchange: mark),
         tool("c1", mark),
         ChatRow(id: "a1", role: "assistant", author: "Codex", body: "Port 7070.", created_at_ms: 4_000, crew_exchange: mark)]
    }

    func testMarkedExchangeIsOneRowAndTheUnmarkedReplyStays() throws {
        var rows = [ChatRow(id: "u0", role: "user", body: "hi", created_at_ms: 1_000)] + exchange(crew)
        rows.insert(ChatRow(id: "p1", role: "assistant", author: "Codex", body: "Jonathan, the port changed.", created_at_ms: 3_500), at: 3)
        let items = transcriptItems(view(rows))
        XCTAssertEqual(items.map(\.id), ["r:u0", "crew:t1", "r:p1"])
        guard case .crewExchange(let mark, let folded) = items[1] else { return XCTFail("exchange item") }
        XCTAssertEqual(folded.map(\.id), ["u1", "c1", "a1"])
        let ends = crewExchangeEnds(mark, rows: folded, companion: "Juniper")
        XCTAssertEqual([ends.from, ends.to], ["Juniper", "Connections crew"])
        XCTAssertEqual(crewExchangeTime(folded), 4_000, "the reply's time")
        XCTAssertEqual(transcriptItemID(forMessage: "a1", in: items), "crew:t1", "a quote jumps to the line")
    }

    func testOpenedExchangeShowsEveryRowWithItsAuthor() {
        let sender = ChatSender(kind: "companion", companion_id: "c-juniper", name: "Juniper")
        var rows = exchange(crew)
        rows[0].author = "You"
        let items = crewExchangeItems(crew, rows: rows, companion: sender)
        XCTAssertEqual(items.map(\.kindName), ["Message", "Tool", "Message"])
        guard case .message(let incoming) = items[0], case .message(let reply) = items[2] else { return XCTFail("messages") }
        XCTAssertEqual(incoming.author, "Agent · Connections crew", "never You")
        XCTAssertEqual(incoming.body, "Which port?")
        XCTAssertEqual(reply.sender?.name, "Juniper")
        XCTAssertEqual(reply.body, "Port 7070.")
    }

    func testOpenedExchangeNamesTheChatTheServiceProvedAndNotTheStoredOne() {
        let unnamed = ChatRowCrewExchange(id: crew.id, name: "", thread_id: "")
        for (stored, mark, shown) in [("Agent", crew, "Agent · Connections crew"), ("Agent · Old title", crew, "Agent · Connections crew"),
                                      ("Agent · Old title", unnamed, "Agent")] {
            var row = exchange(mark)[0]
            row.author = stored
            guard case .message(let incoming) = crewExchangeItems(mark, rows: [row], companion: nil)[0] else { return XCTFail("message") }
            XCTAssertEqual(incoming.author, shown)
        }
    }

    func testWithoutAReplyTheLineIsFromTheOtherChat() {
        let unknown = ChatRowCrewExchange(id: "t1", name: "", thread_id: "")
        let rows = [exchange(unknown)[0]]
        let ends = crewExchangeEnds(unknown, rows: rows, companion: "Juniper")
        XCTAssertEqual([ends.from, ends.to], ["another chat", "Juniper"])
        XCTAssertEqual(crewExchangeTime(rows), 2_000)
    }

    func testLiveExchangeUnfoldsCompletelyWhenTheFieldDisappears() {
        let turn = ChatTurn(turn_id: "t1", status: "running")
        let earlier = [ChatRow(id: "u0", role: "user", body: "hi", created_at_ms: 1_000), tool("c0", nil)]
        let live = transcriptItems(view(earlier + exchange(crew), turn: turn))
        XCTAssertEqual(live.map(\.id), ["r:u0", "r:c0", "crew:t1", "working"])
        XCTAssertEqual(liveToolItemIDs(live, turnActive: true), [], "an earlier turn's tools stay in place")
        let open = transcriptItems(view(earlier + exchange(nil), turn: turn))
        XCTAssertEqual(open.map(\.id), ["r:u0", "r:c0", "r:u1", "r:c1", "r:a1", "working"])
    }

    func testOlderRowsOfTheSameTurnKeepTheRowsIdentity() {
        let rows = exchange(crew)
        XCTAssertEqual(transcriptItems(view([rows[2]])).map(\.id), ["crew:t1"])
        XCTAssertEqual(transcriptItems(view(rows)).map(\.id), ["crew:t1"])
    }

    func testTimeIsShortTodayAndDatedBefore() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let at: Int64 = 1_796_634_000_000 // 2026-12-07 09:00 UTC
        let date = Date(timeIntervalSince1970: TimeInterval(at) / 1000)
        let locale = Locale(identifier: "en_GB")
        XCTAssertEqual(crewExchangeTimeLabel(at, now: date.addingTimeInterval(3600), calendar: utc, locale: locale), "09:00")
        XCTAssertTrue(crewExchangeTimeLabel(at, now: date.addingTimeInterval(200_000), calendar: utc, locale: locale)?.contains("2026") == true)
        XCTAssertNil(crewExchangeTimeLabel(nil))
    }
}
