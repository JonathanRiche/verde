package dev.verdeai.app

import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

/** Streaming the companion thread beside a focused chat (`chat_watch`) and R6 message attribution. */
class CompanionStreamingR6Test {
    @Test fun theActiveCompanionThreadIsWatchedBesideTheFocusedChat() {
        val a = "verde-companions" to "t1"
        val b = "verde-companions" to "t2"
        assertEquals(a to true, watchChange(null, a))
        assertNull(watchChange(a, a))
        // Another companion (or a new conversation): watch the new thread; the core replaces the old.
        assertEquals(b to true, watchChange(a, b))
        // No active companion: stop watching.
        assertEquals(b to false, watchChange(b, null))
        assertNull(watchChange(null, null))
        // The watch is its own intent, independent of `focus`.
        val json = CoreJson.parseToJsonElement(CoreJson.encodeToString(Event.serializer(),
            EventChatWatch(now_ms = 1, wall_time_ms = 2, intent_id = "i", workspace_id = a.first, thread_id = a.second, on = true))).toString()
        assertTrue(json.contains("\"type\":\"chat_watch\""))
    }

    private fun row(role: String, body: String, sender: ChatSender? = null, messageId: String? = null) =
        ChatRow("r", role, body = body, sender = sender, message_id = messageId)
    private val juniper = CompanionEntry("cmp_1", "Juniper", thread_id = "jt")
    private val byId = { id: String -> juniper.takeIf { it.id == id } }
    private val byThread = { t: String -> juniper.takeIf { it.thread_id == t } }
    private fun fenced(from: String) = "<verde_parent_message from_thread=\"$from\">\nRun the tests again.\n</verde_parent_message>\n\n(trailer)"

    @Test fun fencedSteersAlwaysComeFromAnAgent() {
        // With a companion sender: that companion, steered (current roster name).
        val a = messageAuthor(row("system", fenced("x"), ChatSender("companion", "cmp_1", "Old name")), byId, byThread)
        assertEquals("Juniper · steered", authorLabel(a, "Codex"))
        // No sender, but from a companion's thread.
        assertEquals("Juniper · steered", authorLabel(messageAuthor(row("user", fenced("jt")), byId, byThread), "Codex"))
        // Unknown agent: never "You".
        val unknown = messageAuthor(row("user", fenced("other")), byId, byThread)
        assertEquals(MessageAuthor.Agent(true), unknown)
        assertEquals("Agent · steered", authorLabel(unknown, "Codex"))
        // The body is unwrapped whatever the role; the trailer is dropped.
        assertEquals("Run the tests again.", parentSteerBody("system", fenced("x")))
        assertEquals("x", steerFromThread(fenced("x")))
    }

    @Test fun onlyUnfencedHumanSteersAreYouSteered() {
        assertEquals("You · steered", authorLabel(messageAuthor(row("user", "faster please", messageId = "m:steer:1"), byId, byThread), "Codex"))
        assertEquals("You", authorLabel(messageAuthor(row("user", "hello"), byId, byThread), "Codex"))
        // A companion-sent user row shows the companion (avatar and name), not "You".
        val sent = messageAuthor(row("user", "From Juniper", ChatSender("companion", "cmp_1", "Juniper")), byId, byThread)
        assertEquals(MessageAuthor.Companion("Juniper", juniper.avatar, false), sent)
        // An unknown companion id falls back to the sender's name.
        assertEquals("Pip", authorLabel(messageAuthor(row("user", "hi", ChatSender("companion", "gone", "Pip")), byId, byThread), "Codex"))
        assertEquals("Codex", authorLabel(messageAuthor(row("assistant", "done"), byId, byThread), "Codex"))
    }

    @Test fun systemStoredSteersRenderAsMessagesNotNotices() {
        val view = ChatThreadView(
            thread = ThreadSummary("w", "t", "Chat", "claude", null, null, open = true, archived = false, last_activity_at_ms = null,
                status = "idle", history_bucket = "today"),
            rows = listOf(row("system", fenced("x")).copy(id = "s"), row("system", "Compacted.").copy(id = "n")),
            page = ChatPage(has_older = false, cursor = null, loading = false), turn = null, approval = null, usage = null, stale = false, error = null)
        val items = transcriptItems(view)
        assertTrue(items[0] is TranscriptItem.Message)
        assertTrue(items[1] is TranscriptItem.Notice)
    }
}
