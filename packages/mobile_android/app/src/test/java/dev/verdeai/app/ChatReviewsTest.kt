package dev.verdeai.app

import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class ChatReviewsTest {
    private val context get() = RuntimeEnvironment.getApplication()
    private val hosts = setOf("studio", "laptop")
    private val row = ListRow("studio", "Studio", "ws", "chat", "Title", "codex", "", ChatState.Idle, 100, "Verde")

    @Test fun noBackfillAndOpeningBeforeReplyDoesNotDismissTheResult() {
        val reviews = ChatReviews(context)
        reviews.observe(listOf(row), hosts)
        assertNull(reviews.pending(row))
        reviews.observe(listOf(row.copy(state = ChatState.Running)), hosts)
        val result = row.copy(lastActivityMs = 200)
        reviews.observe(listOf(result), hosts)
        assertNotNull(reviews.pending(row))
        val restored = ChatReviews(context)
        assertEquals(reviews.pending(row), restored.pending(row))
        restored.observe(listOf(result.copy(state = ChatState.Running)), hosts)
        assertNull(restored.pending(row))
    }

    @Test fun unreadStaysAfterFocusAndCheckOnlyDismissesOneCompletionOnOneDevice() {
        val unread = row.copy(state = ChatState.Unread)
        val other = unread.copy(hostId = "laptop")
        val reviews = ChatReviews(context)
        reviews.observe(listOf(unread, other), hosts)
        val stamp = checkNotNull(reviews.pending(row))
        reviews.observe(listOf(row, other), hosts)
        assertEquals(stamp, reviews.pending(row))
        reviews.reviewed(row, stamp)
        val restored = ChatReviews(context)
        restored.observe(listOf(unread, other), hosts)
        assertNull(restored.pending(row))
        assertNotNull(restored.pending(other))
        restored.observe(listOf(unread.copy(lastActivityMs = 300)), setOf("studio"))
        restored.reviewed(row, stamp)
        assertEquals(300L, restored.pending(row)?.at)
        assertNull(restored.pending(other))
    }

    @Test fun agentMarkedReviewedSkipsPendingAndResurfacesOnNewActivity() {
        val reviews = ChatReviews(context)
        val agentDone = row.copy(state = ChatState.Unread, lastActivityMs = 200, reviewedAtMs = 200, reviewedBy = "Juniper")
        reviews.observe(listOf(agentDone), hosts)
        assertNull(reviews.pending(agentDone))
        assertEquals("Juniper", agentDone.reviewedBy)
        // Newer activity after the agent ack resurfaces the chat for review.
        val newer = agentDone.copy(lastActivityMs = 350)
        reviews.observe(listOf(newer), hosts)
        assertEquals(350L, reviews.pending(newer)?.at)
    }

    @Test fun excludesAutomatedChatsAndClearsExistingBacklogOnRefreshWhileKeepingHumanChats() {
        val human = row.copy(threadId = "web-thread-human", state = ChatState.Unread, lastActivityMs = 100, humanInitiated = true)
        val agent = row.copy(threadId = "cli-thread-agent", state = ChatState.Unread, lastActivityMs = 110, humanInitiated = false)
        val unlinkedMcp = row.copy(threadId = "custom-mcp", state = ChatState.Unread, lastActivityMs = 120, humanInitiated = false)
        val scheduled = row.copy(threadId = "schedule-thread-1", state = ChatState.Unread, lastActivityMs = 130, humanInitiated = false)
        val remoteCompanion = row.copy(threadId = "remote-thread-1", state = ChatState.Unread, lastActivityMs = 140, humanInitiated = false)
        val humanWithAgentReply = row.copy(threadId = "chat-human-mixed", state = ChatState.Unread, lastActivityMs = 150, humanInitiated = true)

        // Seed pre-upgrade backlog directly in SharedPreferences (simulating the 36-to-review backlog).
        val prefs = context.getSharedPreferences("verde-chat-list", android.content.Context.MODE_PRIVATE)
        prefs.edit().putString(
            "reviews",
            """{
                "${human.reviewKey}":{"at":100,"phase":"Pending"},
                "${agent.reviewKey}":{"at":110,"phase":"Pending"},
                "${unlinkedMcp.reviewKey}":{"at":120,"phase":"Pending"},
                "${scheduled.reviewKey}":{"at":130,"phase":"Pending"},
                "${remoteCompanion.reviewKey}":{"at":140,"phase":"Pending"},
                "${humanWithAgentReply.reviewKey}":{"at":150,"phase":"Pending"}
            }""".trimIndent(),
        ).putString("review.preferred", agent.reviewKey).apply()

        val reviews = ChatReviews(context)
        // Even before observe runs, pending(row) excludes non-human rows.
        assertNull(reviews.pending(agent))
        assertNull(reviews.pending(unlinkedMcp))
        assertNotNull(reviews.pending(human))

        // On refresh, automated backlog entries are cleared without touching genuine human chats.
        val all = listOf(human, agent, unlinkedMcp, scheduled, remoteCompanion, humanWithAgentReply)
        reviews.observe(all, hosts)
        val pending = reviews.pendingRows(all)
        assertEquals(listOf(human.threadId, humanWithAgentReply.threadId), pending.map { it.threadId })
        assertNull(reviews.preferred)

        // Restart preserves the cleaned state; running -> idle on an automated chat never re-adds it.
        val restored = ChatReviews(context)
        restored.observe(listOf(agent.copy(state = ChatState.Running, lastActivityMs = 200)), hosts)
        restored.observe(listOf(agent.copy(state = ChatState.Idle, lastActivityMs = 250)), hosts)
        assertEquals(listOf(human.threadId, humanWithAgentReply.threadId), restored.pendingRows(all).map { it.threadId })
    }

    @Test fun pinOrderAndFavoriteAreIndependentAcrossRestarts() {
        val a = CompanionIdentity("studio", "juniper")
        val b = CompanionIdentity("laptop", "juniper")
        val c = CompanionIdentity("studio", "astra")
        val access = CompanionQuickAccess(context)
        access.save(a, listOf(a, b, c, c), true)
        val restored = CompanionQuickAccess(context)
        assertEquals(listOf(a, b, c), restored.pins)
        assertTrue(restored.showOnPhone)
        restored.save(null, restored.extras, false)
        assertNull(CompanionQuickAccess(context).favorite)
        assertEquals(listOf(b, c), restored.pins)
    }
}
