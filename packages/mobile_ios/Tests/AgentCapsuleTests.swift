import XCTest
@testable import VerdeApp

final class AgentCapsuleTests: XCTestCase {
    func testActiveAgents() {
        var agents = ChatOrchestration()
        agents.links = [ChatLinkedAgent(link_id: "b", status: "running"), ChatLinkedAgent(link_id: "idle"),
                        ChatLinkedAgent(link_id: "a", needs_you: true)]
        agents.subagents = [ChatSubagent(row_id: "c", status: "running"), ChatSubagent(row_id: "done")]
        agents.waiting_count = 3
        let avatars = agents.avatars("parent")
        XCTAssertEqual(avatars.map(\.id), ["link:a", "link:b", "row:c"])
        XCTAssertEqual(avatars.last?.provider, "parent")
        XCTAssertEqual(agents.agentLabel(), "3 working")
        agents.needs_you = true
        agents.approval_count = 1
        XCTAssertEqual(agents.agentLabel(), "1 needs you")
        let signature = AgentSignature(ids: avatars.map(\.id), approvals: 0)
        XCTAssertTrue(signature.covers(.init(ids: ["row:c"], approvals: 0)))
        XCTAssertFalse(signature.covers(.init(ids: signature.ids, approvals: 1)))
        XCTAssertFalse(signature.covers(.init(ids: ["link:new"], approvals: 0)))
    }

    func testAFailedRequestDoesNotSayLoading() {
        var agents = ChatOrchestration()
        XCTAssertEqual(agentsPlaceholder(nil), "Loading agents…")
        XCTAssertEqual(agentsPlaceholder(agents), "Loading agents…")
        agents.error = LocalError(code: "timeout", message: "")
        XCTAssertNil(agentsPlaceholder(agents))
        agents.loaded = true
        XCTAssertEqual(agentsPlaceholder(agents), "No agents yet. Linked chats and subagents will appear here.")
    }

    func testElapsed() {
        XCTAssertEqual(agentTime(-1), "0:00")
        XCTAssertEqual(agentTime(3599999), "59:59")
        XCTAssertEqual(agentTime(3601000), "1:00:01")
    }
}
