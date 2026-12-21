package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.serialization.json.Json
import org.junit.Assert.*
import org.junit.Test

/** New chat's "No workspace": always offered first; the host's general workspace is that row, not a project. */
class NoWorkspaceTest {
    private fun ws(id: String, label: String, rank: Long, open: Boolean = true, none: Boolean = false) =
        Workspace(id, label, "/$id", open, emptyList(), emptyList(), recency_rank = rank, no_workspace = none)

    private val projects = listOf(ws("verde", "verde", 1), ws("mirage", "mirage", 0), ws("old", "old", 2, open = false))

    @Test fun noWorkspaceIsTheFirstChoiceAndTheHostsGeneralWorkspaceIsNotListedTwice() {
        val all = projects + ws("9a1b", "No workspace", 3, none = true) + ws(COMPANIONS_WORKSPACE_ID, "Companions", 4)
        assertEquals(listOf(NO_WORKSPACE, "verde", "mirage"), newChatWorkspaceChoices(all).map { it.id })
        assertEquals(NO_WORKSPACE_LABEL, newChatWorkspaceChoices(all).first().label)
        assertEquals(listOf(NO_WORKSPACE), newChatWorkspaceChoices(emptyList()).map { it.id })
    }

    @Test fun theStartingChoiceKeepsProjectsAndMapsTheGeneralWorkspaceToNoWorkspace() {
        val general = ws("9a1b", "No workspace", 0, none = true)
        val all = projects + general
        // The most recent project, never the general workspace, when nothing is requested.
        assertEquals("mirage", newChatInitialWorkspace(all, null))
        assertEquals("verde", newChatInitialWorkspace(all, "verde"))
        // A drawer scoped to "No workspace" (its real id) opens the sheet on that row.
        assertEquals(NO_WORKSPACE, newChatInitialWorkspace(all, general.workspace_id))
        assertEquals(NO_WORKSPACE, newChatInitialWorkspace(all, NO_WORKSPACE))
        // Closed or unknown requests fall back; with no projects, "No workspace".
        assertEquals("mirage", newChatInitialWorkspace(all, "old"))
        assertEquals(NO_WORKSPACE, newChatInitialWorkspace(emptyList(), null))
    }

    @Test fun theCoreFlagDecodes() {
        val json = Json { ignoreUnknownKeys = true }
        val decoded = json.decodeFromString<Workspace>(
            """{"workspace_id":"9a1b","label":"No workspace","path":"/w","open":true,"panes":[],"threads":[],"no_workspace":true}""")
        assertTrue(decoded.no_workspace)
        assertFalse(json.decodeFromString<Workspace>("""{"workspace_id":"a","label":"a","path":"/a","open":true,"panes":[],"threads":[]}""").no_workspace)
    }
}
