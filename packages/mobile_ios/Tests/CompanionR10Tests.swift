import XCTest
@testable import VerdeApp

/// R10: change-chip detail (record mirror, lines, states, change ids, legacy "Requested change").
final class CompanionR10Tests: XCTestCase {
    private func tool(_ id: String, title: String, status: String = "completed", input: String = "{}", output: String = "{}") -> ChatRow {
        ChatRow(id: id, role: "assistant", kind: "tool", body: "", created_at_ms: 1_000,
                tool: ChatTool(id: "call_" + id, kind: "mcp", status: status, title: title, input: input, output: output))
    }

    private func view(_ json: String) throws -> CompanionChangeView {
        try JSONDecoder().decode(CompanionChangeView.self, from: Data(json.utf8))
    }

    func testAppendAndReplaceLines() throws {
        // client_core's flattened `companion_change:<key>` view (generated `CompanionChangeView`).
        let append = try view(#"""
        {"key":"chg_1","state":"ready","reason":"","refreshing":false,
         "change":{"id":"chg_1","tool":"update_soul","target":"soul","op":"append","created_at_ms":5,
         "summary":"Added 2 lines to SOUL.md","file":"SOUL.md",
         "hunks":[{"kind":"context","text":"…","gap":true},{"kind":"context","text":"Be kind."},{"kind":"add","text":"Talk like a teammate.\nKeep it casual."}],
         "fields":[],"before_bytes":8,"after_bytes":45,"truncated":false,"pending":false,"unavailable":""}}
        """#)
        XCTAssertEqual(companionChangePhase(supported: true, view: append, loadCode: nil), .ready)
        let change = try XCTUnwrap(append.change)
        XCTAssertEqual(companionChangeSummaryLine(change), "Added 2 lines to SOUL.md")
        let lines = companionChangeLines(change)
        XCTAssertEqual(lines, [CompanionChangeLine(kind: .context, text: "⋯"),
                               CompanionChangeLine(kind: .context, text: "Be kind."),
                               CompanionChangeLine(kind: .add, text: "Talk like a teammate."),
                               CompanionChangeLine(kind: .add, text: "Keep it casual.")])
        XCTAssertEqual(companionChangeCopyText(lines), "  ⋯\n  Be kind.\n+ Talk like a teammate.\n+ Keep it casual.")

        let replace = try view(#"""
        {"state":"ready","change":{"id":"chg_2","op":"replace","hunks":[{"kind":"remove","text":"Formal."},{"kind":"add","text":"Casual."}],"truncated":true}}
        """#)
        XCTAssertEqual(companionChangePhase(supported: true, view: replace, loadCode: nil), .ready)
        XCTAssertEqual(companionChangeLines(replace.change).map(\.prefix), ["\u{2212} ", "+ "], "a replacement is a −/+ pair")
        XCTAssertEqual(replace.change?.truncated, true)
        XCTAssertNil(companionChangeSummaryLine(try XCTUnwrap(replace.change)))
    }

    func testFieldLines() throws {
        let fields = try view(#"""
        {"state":"ready","change":{"id":"chg_3","target":"autonomy","op":"update","pending":true,
         "fields":[{"name":"autonomy","before":"careful","after":"steady"},{"name":"routines_freely","after":"on"},{"name":"orders","before":"x"}]}}
        """#)
        XCTAssertEqual(companionChangePhase(supported: true, view: fields, loadCode: nil), .ready)
        XCTAssertEqual(fields.change?.pending, true)
        XCTAssertEqual(companionChangeLines(fields.change), [
            CompanionChangeLine(kind: .remove, text: "autonomy: careful"),
            CompanionChangeLine(kind: .add, text: "autonomy: steady"),
            CompanionChangeLine(kind: .add, text: "routines freely: on"),
            CompanionChangeLine(kind: .remove, text: "orders: x"),
        ])
    }

    func testPhases() throws {
        XCTAssertEqual(companionChangePhase(supported: false, view: nil, loadCode: nil), .legacy, "off: honest legacy text")
        XCTAssertEqual(companionChangePhase(supported: true, view: nil, loadCode: nil), .loading)
        XCTAssertEqual(companionChangePhase(supported: true, view: nil, loadCode: "method_not_found"), .legacy)
        XCTAssertEqual(companionChangePhase(supported: true, view: nil, loadCode: "rejected"), .legacy, "an older core")
        XCTAssertEqual(companionChangePhase(supported: true, view: nil, loadCode: "timeout"), .error("timeout"))
        XCTAssertEqual(companionChangePhase(supported: true, view: try view(#"{"key":"k","state":"loading"}"#), loadCode: nil), .loading)
        XCTAssertEqual(companionChangePhase(supported: true, view: try view(#"{"state":"legacy","reason":"unsupported"}"#), loadCode: nil),
                       .legacy, "an older daemon is not an error")
        XCTAssertEqual(companionChangePhase(supported: true, view: try view(#"{"state":"error","error":{"code":"offline","message":"x"}}"#),
                                            loadCode: nil), .error("offline"))
        XCTAssertEqual(companionChangePhase(supported: true, view: try view(#"{"state":"unavailable","reason":"redacted","change":{"id":"c","unavailable":"redacted"}}"#),
                                            loadCode: nil), .unavailable("redacted"))
        XCTAssertEqual(companionChangePhase(supported: true, view: try view(#"{"state":"unavailable","reason":"not_found"}"#), loadCode: nil),
                       .unavailable("expired"), "a dropped row")
        XCTAssertEqual(companionChangePhase(supported: true, view: try view(#"{"state":"ready","change":{"id":"c","unavailable":"expired"}}"#),
                                            loadCode: nil), .unavailable("expired"))
        XCTAssertEqual(companionChangeUnavailableText("redacted"), "This was later forgotten, so it isn't shown.")
        XCTAssertEqual(companionChangeUnavailableText("expired"), "This change is too old to show.")
    }

    func testChangeIDFromToolResult() {
        XCTAssertEqual(companionChangeID(fromToolOutput: #"{"ok":true,"change_id":"chg_0123456789abcdef"}"#), "chg_0123456789abcdef")
        let mcp = #"{"content":[{"type":"text","text":"{\"memory_id\":\"m1\",\"change_id\":\"chg_aa\"}"}]}"#
        XCTAssertEqual(companionChangeID(fromToolOutput: mcp), "chg_aa", "inside MCP text content")
        XCTAssertEqual(companionChangeID(fromToolOutput: #"Saved. {"change_id": "chg_bb""#), "chg_bb", "a clipped result")
        XCTAssertNil(companionChangeID(fromToolOutput: #"{"ok":true}"#), "legacy results have none")
        XCTAssertNil(companionChangeID(fromToolOutput: nil))
    }

    func testRequestedChange() {
        XCTAssertEqual(companionRequestedChange(input: #"{"thread_id":"t","append":"Talk like a teammate."}"#), "Talk like a teammate.")
        XCTAssertEqual(companionRequestedChange(input: #"{"thread_id":"t","level":"steady","reason":"asked"}"#), "level: steady\nreason: asked")
        XCTAssertEqual(companionRequestedChange(input: #"{"caller_token":"secret","routines_freely":true}"#), "routines freely: yes")
        XCTAssertNil(companionRequestedChange(input: #"{"thread_id":"t"}"#))
        XCTAssertNil(companionRequestedChange(input: nil))
    }

    func testChipsCarryTheirEvent() {
        let soul = tool("1", title: "verde · update_soul", input: #"{"append":"Casual."}"#, output: #"{"ok":true,"change_id":"chg_9"}"#)
        let old = tool("2", title: "verde · update_user", input: #"{"body":"Name: J"}"#)
        let forget = tool("3", title: "verde · forget", input: #"{"text":"old phone"}"#)
        let finish = tool("4", title: "verde · finish_setup")
        let chips = selfToolChips([soul, old, forget, finish])
        XCTAssertEqual(chips.map(\.text), ["✏️ Updated personality", "✏️ Updated what it knows about you", "🧹 Forgot a memory", "✓ Setup finished"])
        XCTAssertEqual(chips[0].change?.changeID, "chg_9")
        XCTAssertEqual(chips[0].change?.key, "chg_9")
        XCTAssertEqual(chips[0].change?.selector, "companion_change:chg_9")
        XCTAssertEqual(chips[0].change?.title, "Updated personality")
        XCTAssertEqual(chips[1].change?.changeID, "", "legacy: looked up by tool call")
        XCTAssertEqual(chips[1].change?.key, "tool:call_2", "client_core's key for a tool-call lookup")
        XCTAssertEqual(chips[1].change?.selector, "companion_change:tool:call_2")
        XCTAssertEqual(chips[1].change?.requested, "Name: J")
        XCTAssertEqual(chips[2].change?.title, "Forgot a memory")
        XCTAssertNil(chips[2].change?.requested, "forgotten text is never shown again")
        XCTAssertNil(chips[3].change, "finishing setup changes nothing to show")

        let remembered = rememberedEntries([tool("5", title: "verde · remember", input: #"{"text":"Likes tea"}"#,
                                                 output: #"{"memory_id":"m5","change_id":"chg_r"}"#)])
        XCTAssertEqual(remembered.first?.change?.changeID, "chg_r")
        XCTAssertEqual(remembered.first?.change?.title, "Remembered: Likes tea")

        let rule = ruleToolChips([tool("6", title: "verde · add_rule", input: #"{"scope":"global","text":"manual checks only"}"#)])
        XCTAssertEqual(rule.first?.change?.title, "Rule saved — manual checks only")
        XCTAssertEqual(rule.first?.change?.titled("x").key, "tool:call_6")
        XCTAssertEqual(CompanionChangeRef(title: "x").key, "", "nothing to look up")
    }

    func testIntentTag() {
        XCTAssertEqual(CompanionIntent.tag(.changeLoad), "companion_change_load")
        XCTAssertEqual(CompanionMethod.changeLoad.rawValue, "companion.change.get")
    }
}
