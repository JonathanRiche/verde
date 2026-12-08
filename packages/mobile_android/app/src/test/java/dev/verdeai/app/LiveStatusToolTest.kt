package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.delay
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class LiveStatusToolTest {
    @Test fun everyToolCallReadsCrewAndKeepsOldFailuresAndRemoteScope() = runBlocking {
        var current = CompanionLink(link_id = "l", workspace_id = "ws", local_thread_id = "t", status = "failed", turn_id = "old")
        val old = (1..3).map { CompanionLink(workspace_id = "ws", local_thread_id = "old$it", status = "failed") }
        val remote = CompanionLink(workspace_id = "ws", local_thread_id = "t", status = "failed", host = CompanionLinkHost(runtime_id = "other-host"))
        var calls = 0
        var scope = true
        var offline = false
        val needs = listOf(Pane(id = "p", workspace_id = "ws", thread_id = "t", kind = "chat", title = "Old failure", status = "failed"))
        suspend fun tool() = liveStatusTool("host", "companion", "home", "parent", readCrew = {
            calls++
            check(!offline)
            listOf(current) + old + remote
        }, stillCurrent = { scope }, needs = { needs }, workspaceLabel = { it })
        assertEquals("Failed", tool()["crew"]!!.jsonArray[0].jsonObject["status"]!!.jsonPrimitive.content)
        current = current.copy(status = "running", turn_id = "new")
        val next = tool()
        val crew = next["crew"]!!.jsonArray
        assertEquals(2, calls)
        assertEquals("Running", crew[0].jsonObject["status"]!!.jsonPrimitive.content)
        assertEquals("new", crew[0].jsonObject["turn_id"]!!.jsonPrimitive.content)
        crew.drop(1).forEach { assertEquals("Failed", it.jsonObject["status"]!!.jsonPrimitive.content) }
        assertEquals("other-host", crew.last().jsonObject["runtime_id"]!!.jsonPrimitive.content)
        assertTrue(next["needs_you"]!!.jsonArray.isEmpty())
        assertEquals("fresh", next["freshness"]!!.jsonPrimitive.content)
        assertEquals("parent", next["parent_thread_id"]!!.jsonPrimitive.content)
        val remoteOnly = liveStatusTool("host", "companion", "home", "parent", { listOf(remote) }, { true }, { needs }, { it })
        assertEquals(1, remoteOnly["needs_you"]!!.jsonArray.size)
        offline = true
        val unavailable = tool()
        assertEquals("status_unavailable", unavailable["error"]!!.jsonPrimitive.content)
        assertNull(unavailable["crew"])
        offline = false; scope = false
        assertEquals("scope_changed", tool()["error"]!!.jsonPrimitive.content)
        val timeout = liveStatusTool("host", "companion", "home", "parent", {
            withTimeout(1) { delay(100); emptyList() }
        }, { true }, { needs }, { it })
        assertEquals("status_unavailable", timeout["error"]!!.jsonPrimitive.content)
        val empty = liveStatusTool("host", "companion", "home", "parent", { emptyList() }, { true }, { emptyList() }, { it })
        assertEquals("fresh", empty["freshness"]!!.jsonPrimitive.content)
        assertTrue(empty["crew"]!!.jsonArray.isEmpty())
    }
}
