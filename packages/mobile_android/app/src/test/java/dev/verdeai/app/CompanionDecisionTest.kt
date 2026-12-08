package dev.verdeai.app

import dev.verdeai.core.CompanionNeedsYouCard
import dev.verdeai.core.CoreJson
import dev.verdeai.core.EventCompanionDecisionUpdate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Pure unit tests for pending-decision Needs-you cards on Android. */
class CompanionDecisionTest {
    @Test
    fun decisionCardIsVisibleAndFormatsTitle() {
        val card = CompanionNeedsYouCard(
            kind = "decision",
            id = "dec_0011223344556677",
            companion_id = "cmp_juniper",
            title = "Cut Play internal release",
            summary = "Publish v1.4 to Play internal now?",
            workspace_id = "ws_alpha",
            thread_id = "crew_1",
            decision_id = "dec_0011223344556677",
            waiting_on = "Release chat paused",
            relevance = "Play review takes 2h",
        )
        assertTrue(visibleCard(card))
        assertEquals("Decision: Cut Play internal release", needsCardTitle(card, "Juniper", "Alpha"))
    }

    @Test
    fun decisionUpdateEventSerializesForCore() {
        val event = EventCompanionDecisionUpdate(
            now_ms = 100L,
            wall_time_ms = 200L,
            intent_id = "i-1",
            id = "cmp_juniper",
            decision_id = "dec_0011223344556677",
            action = "snooze",
            snooze_ms = 7_200_000L,
        )
        val encoded = CoreJson.encodeToString(EventCompanionDecisionUpdate.serializer(), event)
        assertTrue(encoded.contains("\"decision_id\":\"dec_0011223344556677\""))
        assertTrue(encoded.contains("\"action\":\"snooze\""))
        assertTrue(encoded.contains("\"snooze_ms\":7200000"))
    }
}
