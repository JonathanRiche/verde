import XCTest
@testable import VerdeApp

final class SubagentTests: XCTestCase {
    func testSubagentSelectorEncoding() {
        XCTAssertEqual(
            subagentSelector("ws-1", "th-1", ["call_1"]),
            "subagent:%5B%22ws-1%22%2C%22th-1%22%2C%22call_1%22%5D"
        )
        XCTAssertEqual(
            subagentSelector("ws-1", "th-1", ["call_1", "call_2"]),
            "subagent:%5B%22ws-1%22%2C%22th-1%22%2C%22call_1%22%2C%22call_2%22%5D"
        )
    }

    func testIsSubagentRowCoversAllDesktopProviders() {
        let claude = ChatRow(
            id: "r1",
            role: "system",
            kind: "tool",
            author: "Subagent",
            body: "Tool:\nAgent\n\nInput:\n{\"description\":\"Audit auth\",\"subagent_type\":\"Explore\"}",
            tool: ChatTool(id: "toolu_1", kind: "subagent", status: "completed", title: "Agent", summary: "Audit auth")
        )
        let codex = ChatRow(
            id: "r2",
            role: "system",
            kind: "tool",
            author: "Tool",
            body: "Tool:\nspawn_agent\n\nInput:\n{\"prompt\":\"Check tests\"}",
            tool: ChatTool(id: "call_codex", kind: "other", status: "in_progress")
        )
        let acp = ChatRow(
            id: "r3",
            role: "system",
            kind: "tool",
            author: "Tool",
            body: "Tool:\ninvoke_subagent\n\nInput:\n{\"prompt\":\"Inspect\"}",
            tool: ChatTool(id: "call_acp", kind: "other", status: "completed")
        )
        let opencode = ChatRow(
            id: "r4",
            role: "system",
            kind: "tool",
            author: "Tool",
            body: "Tool:\nrun task\n\nOutput:\n<task id=\"ses_123\">Done</task>",
            tool: ChatTool(id: "call_oc", kind: "other", status: "completed")
        )
        let regularRead = ChatRow(
            id: "r5",
            role: "system",
            kind: "tool",
            author: "Read",
            body: "Tool:\nRead\n\nInput:\n{\"path\":\"README.md\"}",
            tool: ChatTool(id: "call_read", kind: "read", status: "completed", title: "Read", summary: "README.md")
        )

        XCTAssertTrue(isSubagentRow(claude))
        XCTAssertTrue(isSubagentRow(codex))
        XCTAssertTrue(isSubagentRow(acp))
        XCTAssertTrue(isSubagentRow(opencode))
        XCTAssertFalse(isSubagentRow(regularRead))

        XCTAssertEqual(subagentRef(claude), "toolu_1")
        XCTAssertEqual(subagentDisplayTitle(claude), "Audit auth")
        XCTAssertEqual(subagentRef(ChatSubagent(row_id: "m1", tool_call_id: "agent-1", title: "Test")), "agent-1")
        XCTAssertEqual(subagentRef(ChatSubagent(row_id: "m2", tool_call_id: nil, title: "Test")), "m2")
        XCTAssertEqual(subagentsHeading("claude"), "Claude subagents")
        XCTAssertEqual(subagentsHeading(nil), "Subagents")
    }
}
