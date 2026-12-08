package dev.verdeai.app

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Scheduled routine runs render as one compact "Routine · name" event, never as your bubble. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class RoutineRowTest {
    @get:Rule val compose = createComposeRule()

    private val prompt = "Say one short, playful line about the weather."
    private fun routine(id: String = "u1", name: String = "Morning check", at: Long? = 1_000, delivery: String = "committed") =
        ChatRow(id, "user", body = prompt, created_at_ms = at, delivery = delivery,
            sender = ChatSender("routine", name = name, schedule_id = "sch-1"))
    private fun reply(id: String = "a1", delivery: String = "committed") =
        ChatRow(id, "assistant", author = "Juniper", body = "Sunny with a chance of puns.", created_at_ms = 2_000, delivery = delivery)
    private fun view(rows: List<ChatRow>, turn: ChatTurn? = null) = ChatThreadView(
        thread = ThreadSummary("w", "t", "Juniper", "claude", null, null, open = true, archived = false, last_activity_at_ms = null,
            status = "idle", history_bucket = "today"),
        rows = rows, page = ChatPage(has_older = false, cursor = null, loading = false), turn = turn, approval = null, usage = null,
        stale = false, error = null)

    @Test fun aRoutineRowIsACompactRoutineItemWithItsPrompt() {
        val item = transcriptItems(view(listOf(routine()))).single()
        assertTrue(item is TranscriptItem.Routine)
        val row = (item as TranscriptItem.Routine).row
        assertEquals("Routine · Morning check", routineLabel(row))
        assertEquals(prompt, row.body)
        // A deleted schedule: just "Routine".
        assertEquals("Routine", routineLabel(routine(name = "")))
        assertEquals("Routine", routineLabel(routine(name = "  ")))
    }

    @Test fun aReopenedTranscriptShowsTheRoutineThenTheReply() {
        val items = transcriptItems(view(listOf(routine(), reply())))
        assertEquals(listOf("r:u1", "r:a1"), items.map { it.key })
        assertTrue(items[0] is TranscriptItem.Routine)
        assertTrue(items[1] is TranscriptItem.Message)
        assertEquals("assistant", (items[1] as TranscriptItem.Message).row.role)
    }

    @Test fun theLiveTailRendersTheSameAndStartsTheTurn() {
        val tool = ChatRow("t1", "system", kind = "tool", body = "", created_at_ms = 1_500,
            tool = ChatTool("t1", "mcp", "in_progress", title = "verde.read", input = "{}"))
        val items = transcriptItems(view(listOf(routine(at = null, delivery = "streaming"), tool, reply(delivery = "streaming")),
            turn = ChatTurn("tu", "running")))
        assertTrue(items[0] is TranscriptItem.Routine)
        assertTrue(items[1] is TranscriptItem.Tool)
        assertTrue(items[2] is TranscriptItem.Message)
        assertTrue(items.last() is TranscriptItem.Working)
        // The routine run starts the live turn: its tool folds under the companion status, the routine stays.
        val live = liveTurnSplit(items)
        assertEquals(listOf("r:t1"), live.hidden.map { it.key })
        assertEquals("r:u1", live.items.first().key)
        // No time yet for the live row: the time is omitted.
        assertNull(routineTimeLabel(null, 5_000))
    }

    @Test fun literalScheduleMarkupFromYouStaysYourMessage() {
        val body = "<verde_schedule id=\"sch-1\" name=\"x\">This turn was started by a Verde scheduled task.</verde_schedule>\n\n<prompt>hi</prompt>"
        val row = ChatRow("u9", "user", body = body)
        val item = transcriptItems(view(listOf(row))).single()
        assertTrue(item is TranscriptItem.Message)
        assertEquals(body, (item as TranscriptItem.Message).row.body)
        assertEquals("You", authorLabel(messageAuthor(row, { null }, { null }), "Codex"))
    }

    @Test fun theRowIsChromeAndExpandsToTheSelectablePrompt() {
        compose.setContent { VerdeTheme { RoutineRow(routine(at = null), now = 5_000) } }
        compose.onNodeWithContentDescription("Routine · Morning check").assertHasClickAction()
        compose.onNodeWithTag("routine-prompt").assertDoesNotExist()
        compose.onNodeWithContentDescription("Routine · Morning check").performClick()
        compose.onNodeWithTag("routine-prompt").assertTextEquals(prompt)
        compose.onNodeWithContentDescription("Copy prompt").assertHasClickAction()
    }
}
