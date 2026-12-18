package dev.verdeai.app

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.ChatRow
import dev.verdeai.core.ChatSubagent
import dev.verdeai.core.ChatSubagentView
import dev.verdeai.core.ChatTool
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class SubagentTest {
    @get:Rule val compose = createComposeRule()

    @Test fun subagentSelectorAndRefsEncodeAndDecode() {
        val single = subagentSelector("ws-1", "th-1", listOf("call_1"))
        assertEquals("subagent:%5B%22ws-1%22%2C%22th-1%22%2C%22call_1%22%5D", single)

        val nested = subagentSelector("ws-1", "th-1", listOf("call_1", "call_2"))
        assertEquals("subagent:%5B%22ws-1%22%2C%22th-1%22%2C%22call_1%22%2C%22call_2%22%5D", nested)

        val encoded = encodeSubagentRefs(listOf("call_1", "nested/2"))
        assertEquals(listOf("call_1", "nested/2"), decodeSubagentRefs(encoded))
    }

    @Test fun isSubagentRowCoversAllDesktopProviders() {
        val claude = ChatRow(
            id = "r1",
            role = "system",
            kind = "tool",
            author = "Subagent",
            body = "Tool:\nAgent\n\nInput:\n{\"description\":\"Audit auth\",\"subagent_type\":\"Explore\"}",
            tool = ChatTool(id = "toolu_1", kind = "subagent", status = "completed", title = "Agent", summary = "Audit auth"),
        )
        val codex = ChatRow(
            id = "r2",
            role = "system",
            kind = "tool",
            author = "Tool",
            body = "Tool:\nspawn_agent\n\nInput:\n{\"prompt\":\"Check tests\"}",
            tool = ChatTool(id = "call_codex", kind = "other", status = "in_progress"),
        )
        val acp = ChatRow(
            id = "r3",
            role = "system",
            kind = "tool",
            author = "Tool",
            body = "Tool:\ninvoke_subagent\n\nInput:\n{\"prompt\":\"Inspect\"}",
            tool = ChatTool(id = "call_acp", kind = "other", status = "completed"),
        )
        val opencode = ChatRow(
            id = "r4",
            role = "system",
            kind = "tool",
            author = "Tool",
            body = "Tool:\nrun task\n\nOutput:\n<task id=\"ses_123\">Done</task>",
            tool = ChatTool(id = "call_oc", kind = "other", status = "completed"),
        )
        val regularRead = ChatRow(
            id = "r5",
            role = "system",
            kind = "tool",
            author = "Read",
            body = "Tool:\nRead\n\nInput:\n{\"path\":\"README.md\"}",
            tool = ChatTool(id = "call_read", kind = "read", status = "completed", title = "Read", summary = "README.md"),
        )

        assertTrue(isSubagentRow(claude))
        assertTrue(isSubagentRow(codex))
        assertTrue(isSubagentRow(acp))
        assertTrue(isSubagentRow(opencode))
        assertFalse(isSubagentRow(regularRead))

        assertEquals("toolu_1", subagentRef(claude))
        assertEquals("Audit auth", subagentDisplayTitle(claude))
        assertEquals("agent-1", subagentRef(ChatSubagent(row_id = "m1", tool_call_id = "agent-1", title = "Test")))
        assertEquals("m2", subagentRef(ChatSubagent(row_id = "m2", tool_call_id = null, title = "Test")))
    }

    @Test fun tappingSubagentRowCardOpensSubagentView() {
        val opened = mutableListOf<String>()
        val row = ChatRow(
            id = "m1",
            role = "system",
            kind = "tool",
            author = "Subagent",
            body = "Tool:\nAgent\n\nInput:\n{\"description\":\"Explore routes\"}",
            tool = ChatTool(id = "toolu_42", kind = "subagent", status = "in_progress", title = "Agent", summary = "Explore routes"),
        )
        compose.setContent {
            VerdeTheme {
                SubagentRowCard(row = row, child = false, onClick = { opened += subagentRef(row) })
            }
        }
        compose.onNodeWithText("Explore routes", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("Subagent \u00b7 Running", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithContentDescription("Subagent: Explore routes, Running").assertIsDisplayed().assertHasClickAction().performClick()
        compose.runOnIdle { assertEquals(listOf("toolu_42"), opened) }
    }

    @Test fun subagentStatusBadgeDisplaysRunningAndDone() {
        compose.setContent {
            VerdeTheme {
                androidx.compose.foundation.layout.Column {
                    SubagentStatusBadge(status = "running", label = "Running", running = true)
                    SubagentStatusBadge(status = "completed", label = "Done", running = false)
                }
            }
        }
        compose.onNodeWithContentDescription("Status: Running").assertIsDisplayed()
        compose.onNodeWithContentDescription("Status: Done").assertIsDisplayed()
    }
}
