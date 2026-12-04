import XCTest
@testable import VerdeApp

/// R8: chips anchored where their tool ran, the compact live status, and reactions.
final class CompanionR8Tests: XCTestCase {
    private func tool(_ id: String, title: String, status: String = "completed", input: String = "{}", output: String = "{}",
                      at: Int64? = nil) -> ChatRow {
        ChatRow(id: id, role: "assistant", kind: "tool", body: "", created_at_ms: at,
                tool: ChatTool(id: "c" + id, kind: "mcp", status: status, title: title, input: input, output: output))
    }

    func testChipsBelongToTheirGroupEvenWithoutATime() {
        // A collapsed group without timestamps still carries its own chips (it isn't pushed to the bottom).
        let group = TranscriptItem.toolGroup([tool("1", title: "ls"), tool("2", title: "verde · update_user", input: #"{"append":"x"}"#)],
                                             subagent: false)
        XCTAssertNil(transcriptItemTime(group))
        let chips = CompanionChipCache().chips(transcriptItemRows(group))
        XCTAssertEqual(chips.selfTools.map(\.text), ["✏️ Updated what it knows about you"])
    }

    func testLiveToolItemsAreTheRunningTurnsOnly() {
        let earlier = TranscriptItem.tool(tool("a", title: "ls"))
        let ask = TranscriptItem.message(ChatRow(id: "u", role: "user", body: "go"))
        let running = TranscriptItem.toolGroup([tool("b", title: "build", status: "running"), tool("c", title: "test")], subagent: false)
        let reply = TranscriptItem.message(ChatRow(id: "r", role: "assistant", body: "…"))
        let items = [earlier, ask, running, reply]
        XCTAssertEqual(liveToolItemIDs(items, turnActive: true), [running.id], "the earlier turn keeps its own row")
        XCTAssertTrue(liveToolItemIDs(items, turnActive: false).isEmpty, "finished turns keep the collapsible group")
        XCTAssertTrue(transcriptToolRunning([running]))
        XCTAssertFalse(transcriptToolRunning([earlier]))
    }

    func testLiveLabels() {
        XCTAssertEqual(companionLiveLabel(waiting: true, toolRunning: true).label, "Needs you")
        XCTAssertEqual(companionLiveLabel(waiting: true, toolRunning: false).state, .waiting)
        XCTAssertEqual(companionLiveLabel(waiting: false, toolRunning: true).label, "Working…")
        XCTAssertEqual(companionLiveLabel(waiting: false, toolRunning: false).state, .thinking)
    }

    func testReactions() throws {
        let json = #"{"emoji":"👍","count":2,"mine":true,"reactors":[{"kind":"user"},{"kind":"companion","companion_id":"cmp_1","name":"Juniper"}]}"#
        let reaction = try JSONDecoder().decode(MessageReaction.self, from: Data(json.utf8))
        XCTAssertEqual(reactionToggle(reaction).on, false, "tapping your own chip removes it")
        var theirs = reaction
        theirs.mine = false
        XCTAssertEqual(reactionToggle(theirs).on, true, "tapping someone else's adds yours")
        XCTAssertEqual(reactionAccessibilityLabel(reaction, companionNames: ["cmp_1": "June"]),
                       "👍, 2 reactions, including yours, from June", "the roster's current name")
        XCTAssertEqual(reactionAccessibilityLabel(theirs), "👍, 2 reactions, from Juniper")
        XCTAssertEqual(reactionEmojis.count, 8)
        let row = ChatRow(id: "row-1", role: "user", body: "hi", message_id: "msg-1")
        XCTAssertEqual(reactionMessageID(row), "msg-1")
        XCTAssertEqual(reactionMessageID(ChatRow(id: "row-2", role: "user", body: "hi")), "row-2")
        XCTAssertTrue(messageReactions(row).isEmpty, "no reactions on a plain message")
        XCTAssertTrue(chatReactionsSupported)
        XCTAssertTrue(reactionAvailable(row), "a stored message")
        XCTAssertFalse(reactionAvailable(ChatRow(id: "turn:t:msg:1", role: "assistant", body: "…", delivery: "streaming")),
                       "not the live turn's provisional rows")
        var reacted = row
        reacted.reactions = [ChatReaction(emoji: "🎉", count: 3, mine: true,
                                          reactors: [ChatReactor(kind: "user"), ChatReactor(kind: "companion", companion_id: "cmp_1", name: "Juniper")])]
        let mapped = messageReactions(reacted)
        XCTAssertEqual(mapped, [MessageReaction(emoji: "🎉", count: 3, mine: true,
                                                reactors: [MessageReactor(kind: "user"), MessageReactor(kind: "companion", companion_id: "cmp_1", name: "Juniper")])])
        XCTAssertEqual(reactionToggle(mapped[0]).on, false)
        let fromCore = try JSONDecoder().decode(ChatRow.self, from: Data(#"{"id":"r","role":"assistant","body":"ok","reactions":[{"emoji":"👍","count":1,"mine":false,"reactors":[{"kind":"companion","companion_id":"cmp_2"}]}]}"#.utf8))
        XCTAssertEqual(messageReactions(fromCore).first?.reactors.first?.companion_id, "cmp_2")
        XCTAssertEqual(messageReactions(fromCore).first?.mine, false)
    }

    func testChatReactEventWire() throws {
        let event = Event.chat_react(EventChatReact(now_ms: 0, wall_time_ms: 0, intent_id: "i1", workspace_id: "ws",
                                                    thread_id: "t", message_id: "msg-1", emoji: "👍", on: false))
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any]
        XCTAssertEqual(object?["type"] as? String, "chat_react")
        XCTAssertEqual(object?["message_id"] as? String, "msg-1")
        XCTAssertEqual(object?["emoji"] as? String, "👍")
        XCTAssertEqual(object?["on"] as? Bool, false)
    }
}
