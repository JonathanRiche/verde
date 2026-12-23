package dev.verdeai.app

import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Tool cards start collapsed in every chat, and a card the user opens stays open in that chat only. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class OpenedCardsTest {
    @get:Rule val compose = createComposeRule()
    private val store = object : SecureStore {
        val values = mutableMapOf<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }
    private val visits = mutableListOf<ViewModelStore>()

    /** One visit to a chat: like the app, it has its own view model. */
    private class Visit(val model: TranscriptModel, val rows: List<ChatRow>, val compact: Boolean, val view: List<String>)
    private var visit by mutableStateOf<Visit?>(null)

    @Before fun fresh() = OpenedCards.clear()
    @After fun cleanup() { compose.runOnUiThread { visit = null; visits.forEach { it.clear() } }; compose.waitForIdle() }

    private fun tool(id: String, title: String, failed: Boolean = false) = ChatRow(id = id, role = "system", kind = "tool",
        author = title, body = "body", tool = ChatTool(id = "c$id", kind = "execute", status = if (failed) "failed" else "completed",
            title = title, summary = "run", output = "output of $title"))
    private fun text(id: String) = ChatRow(id = id, role = "system", author = "Notice", body = "note $id")

    /** A group [one, two (failed)], then a lone failed call. Every chat reuses the row ids, as imported chats do. */
    private val rows = listOf(tool("1", "one"), tool("2", "two", failed = true), text("3"), tool("4", "lone", failed = true), text("5"))

    private fun open(thread: String, host: String = "alpha", rows: List<ChatRow> = this.rows, compact: Boolean = false, view: List<String> = emptyList()) {
        compose.runOnUiThread {
            val models = ViewModelStore().also { visits += it }
            fun <T : ViewModel> factory(make: () -> T) = object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST") override fun <V : ViewModel> create(modelClass: Class<V>): V = make() as V
            }
            val hosts = ViewModelProvider(models, factory { HostsModel(store) { error("no host is contacted") } })[HostsModel::class.java]
            val model = ViewModelProvider(models, factory { TranscriptModel(hosts, MutableStateFlow(BrowseState(hostId = host)), "ws", thread) })[TranscriptModel::class.java]
            visit = Visit(model, rows, compact, view)
        }
        compose.waitForIdle()
    }

    private fun show() = compose.setContent {
        VerdeTheme {
            val now = visit
            if (now != null) key(now) {
                val thread = ChatThreadView(ThreadSummary("ws", now.model.threadId, "Chat", "codex", null, "", true, false, 0L, "idle", "Today"),
                    now.rows, ChatPage(false, null, false), null, null, null, false, null)
                TranscriptList(transcriptItems(thread), TranscriptState(workspaceId = "ws", threadId = now.model.threadId, thread = thread),
                    TranscriptContext(now.model, 0L, {}), if (now.compact) CompactTranscriptRenderers else TranscriptRenderers.Default, cardView = now.view)
            }
        }
    }

    private fun header(label: String) = compose.onNode(hasContentDescription(label, substring = true) and hasClickAction())
    private fun state(label: String) = header(label).fetchSemanticsNode().config.getOrNull(SemanticsProperties.StateDescription)
    private val group = "2 tool calls"

    @Test fun everyChatOpensCollapsedFailuresIncluded() {
        show()
        for (thread in listOf("a", "b", "a")) {
            open(thread)
            assertEquals("Collapsed", state(group))
            assertEquals("Collapsed", state("Failed, lone"))
            compose.onAllNodesWithText("output of", substring = true).assertCountEquals(0)
        }
    }

    @Test fun anOpenedCardSurvivesAReturnAndTouchesNothingElse() {
        show()
        open("a")
        header(group).performClick()
        compose.waitForIdle()
        // The group's failed call is its own card and stays closed.
        assertEquals("Collapsed", state("Failed, two"))
        open("b")
        assertEquals("Collapsed", state(group))
        assertEquals("Collapsed", state("Failed, lone"))
        // The same chat on another device, and a subagent's view of it, are their own.
        open("a", host = "beta")
        assertEquals("Collapsed", state(group))
        open("a", view = listOf("call-1"))
        assertEquals("Collapsed", state(group))
        open("a")
        assertEquals("Expanded", state(group))
        assertEquals("Collapsed", state("Failed, two"))
        assertEquals("Collapsed", state("Failed, lone"))
        // Closed again: it stays closed.
        header(group).performClick()
        compose.waitForIdle()
        open("b"); open("a")
        assertEquals("Collapsed", state(group))
    }

    @Test fun anOpenedGroupStaysOpenWhenOlderHistoryExtendsIt() {
        show()
        open("a")
        header(group).performClick()
        compose.waitForIdle()
        open("a", rows = listOf(tool("0", "older")) + rows)
        assertEquals("Expanded", state("3 tool calls"))
        assertEquals("Collapsed", state("Completed, older"))
        assertEquals("Collapsed", state("Failed, lone"))
    }

    @Test fun theCompanionsCompactRowsFollowTheSameRules() {
        show()
        open("moss", compact = true)
        compose.onAllNodesWithText("body").assertCountEquals(0)
        compose.onNodeWithText("lone").performClick()
        compose.waitForIdle()
        compose.onAllNodesWithText("body").assertCountEquals(1)
        open("juniper", compact = true)
        compose.onAllNodesWithText("body").assertCountEquals(0)
        open("moss", compact = true)
        compose.onAllNodesWithText("body").assertCountEquals(1)
    }
}
