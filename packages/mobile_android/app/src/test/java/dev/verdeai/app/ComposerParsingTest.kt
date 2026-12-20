package dev.verdeai.app

import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Test

/** Pure composer parsing, mirroring the web client's composer_commands.ts / followups.ts. */
class ComposerParsingTest {
    @Test fun tokensFollowTheCaretLikeTheWebComposer() {
        assertEquals(ComposerToken(4, 13, "src/m"), fileMentionAtCaret("see @src/main now", 10))
        assertNull(fileMentionAtCaret("mail a@b", 3))
        assertNull(fileMentionAtCaret("@x", 0))
        assertEquals(ComposerToken(1, 5, "co"), slashTokenAtCaret(" /com args", 4))
        assertNull(slashTokenAtCaret("//literal", 3))
        assertNull(slashTokenAtCaret("/com args", 7))
    }

    @Test fun acceptingSuggestionsValidatesAndSpaces() {
        val v = TextFieldValue("look at @src", TextRange(12))
        assertEquals(TextFieldValue("look at @src/main.zig ", TextRange(22)), acceptFileMention(v, "src/main.zig"))
        for (bad in listOf("", "/etc/passwd", "../x", "a//b", "C:/x", "a\\b", "a\nb")) assertNull(bad, acceptFileMention(v, bad))
        assertEquals(TextFieldValue("/compact ", TextRange(9)), acceptSlashCommand(TextFieldValue("/co", TextRange(3)), "/compact"))
        assertNull(acceptSlashCommand(TextFieldValue("/co", TextRange(3)), "//x"))
    }

    @Test fun actionsAndFollowupKindsMatchTheDesktop() {
        assertEquals(ComposerAction.Shell, composerAction("!ls -la"))
        assertEquals(ComposerAction.Prompt, composerAction("!!not a command"))
        assertEquals(ComposerAction.Slash("/review", "main  branch"), composerAction("  /review main  branch "))
        assertEquals(ComposerAction.Literal("/path is literal"), composerAction("//path is literal"))
        assertEquals(ComposerAction.Prompt, composerAction("hello /there"))
        assertEquals(EventFollowupSubmitKind.steer, followupKind("claude", images=false))
        assertEquals(EventFollowupSubmitKind.steer, followupKind("antigravity", images=false))
        assertEquals(EventFollowupSubmitKind.steer, followupKind("codex", images=false))
        assertEquals(EventFollowupSubmitKind.steer, followupKind("pi", images=false))
        assertEquals(EventFollowupSubmitKind.steer, followupKind("fx", images=false))
        assertEquals(EventFollowupSubmitKind.queue, followupKind("fx", images=true))
        assertEquals(EventFollowupSubmitKind.queue, followupKind("claude", images=true))
        assertEquals(EventFollowupSubmitKind.queue, followupKind("cursor", images=false))
        assertEquals(EventFollowupSubmitKind.queue, followupKind("opencode", images=true))
        assertEquals(EventFollowupSubmitKind.queue, followupKind(null, images=false))
        assertEquals(listOf(EventFollowupSubmitKind.interrupt, EventFollowupSubmitKind.queue), followupAlternatives("claude", images=false))
        assertEquals(listOf(EventFollowupSubmitKind.interrupt), followupAlternatives("claude", images=true))
        assertEquals(listOf(EventFollowupSubmitKind.interrupt), followupAlternatives("grok", images=false))
        assertEquals(listOf(EventFollowupSubmitKind.ask, EventFollowupSubmitKind.interrupt),
            followupAlternatives("custom-acp", images=false, canAsk=true))
        assertFalse(EventFollowupSubmitKind.ask in followupAlternatives("claude", images=true, canAsk=true))
    }

    @Test fun followupCardModelDescribesLabelsAndActionsPerState() {
        fun followup(
            kind: String = "steer",
            state: String = "pending",
            delivery: String = "uncertain",
            paused: Boolean = true,
            canRetry: Boolean = false,
            canPullBack: Boolean = false,
            canDismiss: Boolean = false,
            canSendAgain: Boolean = false,
        ) = ChatFollowup(
            id = "f-1", kind = kind, state = state, delivery = delivery, turn_id = "turn-1",
            steer_id = "steer-1", next_turn_id = "turn-2", text = "How are we doing on my new asks?",
            paused = paused, can_retry = canRetry, can_pull_back = canPullBack,
            can_dismiss = canDismiss, can_send_again = canSendAgain, checking = false,
        )

        val uncertain = followupCardModel(followup(delivery = "uncertain", canRetry = true, canDismiss = true), EventFollowupSubmitKind.steer)
        assertEquals("Steer follow-up", uncertain.title)
        assertEquals("Unconfirmed", uncertain.statusLabel)
        assertTrue(uncertain.confirmDismiss)
        assertEquals(listOf(FollowupCardAction.CheckDelivery, FollowupCardAction.CopyText, FollowupCardAction.Dismiss), uncertain.actions)

        val notDelivered = followupCardModel(
            followup(state = "not_delivered", delivery = "unsent", canSendAgain = true, canPullBack = true, canDismiss = true),
            EventFollowupSubmitKind.steer,
        )
        assertEquals("Steer not delivered", notDelivered.title)
        assertEquals("Not delivered", notDelivered.statusLabel)
        assertFalse(notDelivered.confirmDismiss)
        assertNull(notDelivered.warning)
        assertEquals(listOf(FollowupCardAction.SendAgain, FollowupCardAction.Edit, FollowupCardAction.CopyText, FollowupCardAction.Dismiss), notDelivered.actions)

        val sending = followupCardModel(followup(delivery = "sending", paused = false), EventFollowupSubmitKind.steer)
        assertEquals("Sending", sending.statusLabel)
        assertTrue(sending.actions.isEmpty())

        val queued = followupCardModel(
            followup(kind = "queue", state = "pending", delivery = "unsent", paused = true, canPullBack = true, canRetry = true, canDismiss = true),
            EventFollowupSubmitKind.queue,
        )
        assertEquals("Queued follow-up", queued.title)
        assertEquals("Not sent", queued.statusLabel)
        assertEquals(listOf(FollowupCardAction.PullBack, FollowupCardAction.Remove, FollowupCardAction.Retry), queued.actions)
    }
}
