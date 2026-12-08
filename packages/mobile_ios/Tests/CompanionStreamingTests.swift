import XCTest
@testable import VerdeApp

/// Smooth companion streaming: chips are parsed once per row version, the transcript extras compare
/// by their inputs, and a visible transcript takes the core's focus back without ping-pong.
final class CompanionStreamingTests: XCTestCase {
    private func tool(_ id: String, title: String, input: String, output: String, status: String = "completed") -> ChatRow {
        ChatRow(id: id, role: "assistant", kind: "tool", body: "",
                tool: ChatTool(id: "c" + id, kind: "mcp", status: status, title: title, input: input, output: output))
    }

    func testChipsAreParsedOncePerRowVersion() {
        let cache = CompanionChipCache()
        let remember = tool("r1", title: "verde · remember", input: #"{"text":"Prefers pnpm"}"#,
                            output: #"{"memory_id":"0123456789abcdef"}"#)
        let soul = tool("r2", title: "verde · update_soul", input: #"{"append":"Concise"}"#, output: "{}")
        let shell = ChatRow(id: "s1", role: "assistant", kind: "tool", body: "",
                            tool: ChatTool(id: "cs1", kind: "shell", status: "completed", title: "ls", output: "memory_id"))
        let message = ChatRow(id: "m1", role: "assistant", body: "Hello")
        for _ in 0..<50 { _ = cache.chips([remember, soul, shell, message]) }
        XCTAssertEqual(cache.parses, 3, "three tool rows, parsed once each; plain messages are never parsed")
        let chips = cache.chips([remember, soul, shell])
        XCTAssertEqual(chips.remembered.map(\.memoryID), ["0123456789abcdef"])
        XCTAssertEqual(chips.remembered.map(\.text), ["Prefers pnpm"])
        XCTAssertEqual(chips.selfTools.map(\.text), ["✏️ Updated personality"])

        // A row that streams on (its output grows) is a new version and parsed again.
        let running = tool("r3", title: "verde · remember", input: #"{"text":"x"}"#, output: "", status: "running")
        _ = cache.chips([running])
        let done = tool("r3", title: "verde · remember", input: #"{"text":"x"}"#, output: #"{"memory_id":"fedcba9876543210"}"#)
        XCTAssertEqual(cache.chips([done]).remembered.map(\.memoryID), ["fedcba9876543210"])
        XCTAssertEqual(cache.parses, 5)
        XCTAssertNil(CompanionChipCache.key(message))
    }

    func testExtrasCompareByTheirInputs() {
        let row = CompanionRow(id: "a", name: "Juniper", thread_id: "t")
        let crew = [CompanionCrewEntry(companion_id: "a", workspace_id: "w", thread_id: "c", title: "Fix CI", status: "running")]
        let key = companionTranscriptExtrasKey(row: row, crew: crew, opened: ["c": 5], cards: [], memoryLink: true)
        let a = CompanionTranscriptExtras(key: key) { _, _, _, _ in nil }
        let b = CompanionTranscriptExtras(key: key) { _, _, _, _ in nil }
        XCTAssertEqual(a, b, "a re-render with the same inputs is not a change")
        var done = crew
        done[0].status = "completed"
        XCTAssertNotEqual(key, companionTranscriptExtrasKey(row: row, crew: done, opened: ["c": 5], cards: [], memoryLink: true))
        XCTAssertNotEqual(key, companionTranscriptExtrasKey(row: row, crew: crew, opened: ["c": 5], cards: ["approval|x"], memoryLink: true))
        XCTAssertNotEqual(CompanionTranscriptExtras(key: "") { _, _, _, _ in nil }, CompanionTranscriptExtras(key: "") { _, _, _, _ in nil },
                          "without a key every value counts as new")
    }

    func testFocusIsTakenBackWithoutPingPong() {
        // Another screen released focus: take it back at once.
        XCTAssertTrue(shouldReclaimFocus(visible: true, focused: true, claimLost: true, released: true, settling: false,
                                         readyEpoch: 3, reclaimEpoch: 3))
        // Another screen holds it: once per ready epoch.
        XCTAssertTrue(shouldReclaimFocus(visible: true, focused: true, claimLost: true, released: false, settling: false,
                                         readyEpoch: 3, reclaimEpoch: 2))
        XCTAssertFalse(shouldReclaimFocus(visible: true, focused: true, claimLost: true, released: false, settling: false,
                                          readyEpoch: 3, reclaimEpoch: 3), "already taken back in this epoch")
        XCTAssertFalse(shouldReclaimFocus(visible: false, focused: true, claimLost: true, released: true, settling: false,
                                          readyEpoch: 3, reclaimEpoch: 0), "only while on screen")
        XCTAssertFalse(shouldReclaimFocus(visible: true, focused: true, claimLost: false, released: false, settling: false,
                                          readyEpoch: 3, reclaimEpoch: 0), "it still holds focus")
        XCTAssertFalse(shouldReclaimFocus(visible: true, focused: true, claimLost: true, released: true, settling: true,
                                          readyEpoch: 3, reclaimEpoch: 0), "never while the host is still connecting")
    }

    func testChatWatchFollowsTheActiveCompanionsChat() {
        let a = CompanionWatchTarget(host: "h1", workspace: "verde-companions", thread: "t1")
        let next = CompanionWatchTarget(host: "h1", workspace: "verde-companions", thread: "t2")
        let other = CompanionWatchTarget(host: "h2", workspace: "verde-companions", thread: "t9")
        XCTAssertTrue(companionWatchSteps(current: a, next: a).isEmpty, "nothing changed, nothing sent")
        XCTAssertEqual(companionWatchSteps(current: nil, next: a).map { $0.on }, [true])
        // A new conversation (or another companion) on the same host: watching it replaces the old one.
        let renewed = companionWatchSteps(current: a, next: next)
        XCTAssertEqual(renewed.map { $0.target }, [next])
        XCTAssertEqual(renewed.map { $0.on }, [true])
        // Companions gone: stop.
        let stop = companionWatchSteps(current: a, next: nil)
        XCTAssertEqual(stop.map { $0.target }, [a])
        XCTAssertEqual(stop.map { $0.on }, [false])
        // Another host: the old host's core stops, the new one starts.
        let moved = companionWatchSteps(current: a, next: other)
        XCTAssertEqual(moved.map { $0.target }, [a, other])
        XCTAssertEqual(moved.map { $0.on }, [false, true])
    }
}
