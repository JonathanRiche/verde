package dev.verdeai.app

import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

class AgentCapsuleTest {
    @Test fun activeAgents() {
        val agents = ChatOrchestration(links = listOf(ChatLinkedAgent("b", status = "running"),
            ChatLinkedAgent("idle"), ChatLinkedAgent("a", needs_you = true)),
            subagents = listOf(ChatSubagent("c", status = "running"), ChatSubagent("done")), waiting_count = 3)
        val avatars = agents.avatars("parent")
        assertEquals(listOf("link:a", "link:b", "row:c"), avatars.map { it.id })
        assertEquals("parent", avatars.last().provider)
        assertEquals("3 working", agents.agentLabel())
        assertEquals("1 needs you", agents.copy(needs_you = true, approval_count = 1).agentLabel())
        val signature = AgentSignature(avatars.map { it.id }, 0)
        assertTrue(signature.covers(AgentSignature(listOf("row:c"), 0)))
        assertFalse(signature.covers(signature.copy(approvals = 1)))
        assertFalse(signature.covers(AgentSignature(listOf("link:new"), 0)))
    }

    @Test fun elapsed() {
        assertEquals("0:00", agentTime(-1))
        assertEquals("59:59", agentTime(3599999))
        assertEquals("1:00:01", agentTime(3601000))
    }
}
