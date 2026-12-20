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
