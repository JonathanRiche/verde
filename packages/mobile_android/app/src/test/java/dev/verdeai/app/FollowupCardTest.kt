package dev.verdeai.app

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.ChatFollowup
import dev.verdeai.core.EventFollowupSubmitKind
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Labels, actions, and confirmation flow for every follow-up card state. */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w411dp-h891dp")
class FollowupCardTest {
    @get:Rule val compose = createComposeRule()

    private fun followup(
        kind: String = "steer",
        state: String = "pending",
        delivery: String = "uncertain",
        text: String = "How are we doing on my new asks?",
        paused: Boolean = true,
        canRetry: Boolean = false,
        canPullBack: Boolean = false,
        canDismiss: Boolean = false,
        canSendAgain: Boolean = false,
        checking: Boolean = false,
    ) = ChatFollowup(
        id = "f-1",
        kind = kind,
        state = state,
        delivery = delivery,
        turn_id = "turn-1",
        steer_id = "steer-1",
        next_turn_id = "turn-2",
        text = text,
        paused = paused,
        can_retry = canRetry,
        can_pull_back = canPullBack,
        can_dismiss = canDismiss,
        can_send_again = canSendAgain,
        checking = checking,
    )

    @Test fun modelDescribesLabelsAndActionsPerState() {
        val uncertain = followupCardModel(
            followup(delivery = "uncertain", canRetry = true, canDismiss = true),
            EventFollowupSubmitKind.steer,
        )
        assertEquals("Steer follow-up", uncertain.title)
        assertEquals("Unconfirmed", uncertain.statusLabel)
        assertTrue(uncertain.confirmDismiss)
        assertEquals(
            listOf(FollowupCardAction.CheckDelivery, FollowupCardAction.CopyText, FollowupCardAction.Dismiss),
            uncertain.actions,
        )

        val notDelivered = followupCardModel(
            followup(state = "not_delivered", delivery = "unsent", canSendAgain = true, canPullBack = true, canDismiss = true),
            EventFollowupSubmitKind.steer,
        )
        assertEquals("Steer not delivered", notDelivered.title)
        assertEquals("Not delivered", notDelivered.statusLabel)
        assertFalse(notDelivered.confirmDismiss)
        assertNull(notDelivered.warning)
        assertEquals(
            listOf(FollowupCardAction.SendAgain, FollowupCardAction.Edit, FollowupCardAction.CopyText, FollowupCardAction.Dismiss),
            notDelivered.actions,
        )

        val sending = followupCardModel(
            followup(delivery = "sending", paused = false),
            EventFollowupSubmitKind.steer,
        )
        assertEquals("Sending", sending.statusLabel)
        assertTrue(sending.actions.isEmpty())

        val queued = followupCardModel(
            followup(kind = "queue", state = "pending", delivery = "unsent", paused = true, canPullBack = true, canRetry = true, canDismiss = true),
            EventFollowupSubmitKind.queue,
        )
        assertEquals("Queued follow-up", queued.title)
        assertEquals("Not sent", queued.statusLabel)
        assertEquals(
            listOf(FollowupCardAction.PullBack, FollowupCardAction.Remove, FollowupCardAction.Retry),
            queued.actions,
        )
    }

    @Test fun uncertainCardChecksDeliveryCopiesAndConfirmsLocalDismiss() {
        var checked = 0
        var sentAgain = 0
        var copied: String? = null
        val dismissed = mutableListOf<Boolean>()
        val item = followup(delivery = "uncertain", canRetry = true, canDismiss = true)

        compose.setContent {
            VerdeTheme {
                FollowupCard(
                    f = item,
                    kind = EventFollowupSubmitKind.steer,
                    busy = false,
                    sendPending = false,
                    onCheckDelivery = { checked++ },
                    onSendAgain = { sentAgain++ },
                    onRetry = {},
                    onPullBack = {},
                    onCancel = {},
                    onDismiss = { dismissed.add(it) },
                    onCopy = { copied = it },
                )
            }
        }

        compose.onNodeWithText("Unconfirmed").assertIsDisplayed()
        compose.onNodeWithText("Check delivery").assertIsDisplayed().performClick()
        assertEquals(1, checked)
        assertEquals(0, sentAgain)
        compose.onNodeWithText("Send again").assertDoesNotExist()
        compose.onNodeWithText("Retry").assertDoesNotExist()

        compose.onNodeWithText("Copy text").performClick()
        assertEquals(item.text, copied)

        // Dismiss asks for explicit confirmation with plain explanation and draft recovery option.
        compose.onNodeWithText("Dismiss").performClick()
        compose.onNodeWithTag(COMPOSER_FOLLOWUP_DISMISS_DIALOG).assertIsDisplayed()
        compose.onNode(hasText("may or may not have reached the agent", substring = true) and hasAnyAncestor(isDialog())).assertIsDisplayed()
        compose.onNode(hasText("only removes it from this phone and doesn't resend", substring = true) and hasAnyAncestor(isDialog())).assertIsDisplayed()
        compose.onNode(hasText("Put in draft") and hasAnyAncestor(isDialog())).performClick()
        assertEquals(listOf(true), dismissed)

        // Plain dismiss without restoring to draft.
        compose.onNodeWithText("Dismiss").performClick()
        compose.onNode(hasText("Dismiss") and hasAnyAncestor(isDialog())).performClick()
        assertEquals(listOf(true, false), dismissed)
    }

    @Test fun checkingStateDisablesCheckDeliveryButton() {
        var checked = 0
        compose.setContent {
            VerdeTheme {
                FollowupCard(
                    f = followup(delivery = "uncertain", canRetry = false, canDismiss = true, checking = true),
                    kind = EventFollowupSubmitKind.steer,
                    busy = false,
                    sendPending = false,
                    onCheckDelivery = { checked++ },
                    onSendAgain = {},
                    onRetry = {},
                    onPullBack = {},
                    onCancel = {},
                    onDismiss = {},
                    onCopy = {},
                )
            }
        }
        compose.onNodeWithText("Checking\u2026").assertIsNotEnabled()
        assertEquals(0, checked)
    }

    @Test fun notDeliveredCardOffersSendAgainEditCopyAndDismissAndDisablesWhileSending() {
        var sentAgain = 0
        var edited = 0
        val dismissed = mutableListOf<Boolean>()
        val item = followup(
            state = "not_delivered",
            delivery = "unsent",
            canSendAgain = true,
            canPullBack = true,
            canDismiss = true,
        )

        compose.setContent {
            VerdeTheme {
                FollowupCard(
                    f = item,
                    kind = EventFollowupSubmitKind.steer,
                    busy = false,
                    sendPending = false,
                    onCheckDelivery = {},
                    onSendAgain = { sentAgain++ },
                    onRetry = {},
                    onPullBack = { edited++ },
                    onCancel = {},
                    onDismiss = { dismissed.add(it) },
                    onCopy = {},
                )
            }
        }

        compose.onNodeWithText("Not delivered").assertIsDisplayed()
        compose.onNodeWithText("Check delivery").assertDoesNotExist()
        compose.onNodeWithText("Send again").assertIsEnabled().performClick()
        assertEquals(1, sentAgain)
        compose.onNodeWithText("Edit").performClick()
        assertEquals(1, edited)
        compose.onNodeWithText("Dismiss").performClick()
        compose.onNodeWithTag(COMPOSER_FOLLOWUP_DISMISS_DIALOG).assertDoesNotExist()
        assertEquals(listOf(false), dismissed)
    }

    @Test fun sendAgainIsDisabledWhileAnotherSendIsInFlight() {
        var sentAgain = 0
        compose.setContent {
            VerdeTheme {
                FollowupCard(
                    f = followup(state = "not_delivered", delivery = "unsent", canSendAgain = true, canPullBack = true, canDismiss = true),
                    kind = EventFollowupSubmitKind.steer,
                    busy = false,
                    sendPending = true,
                    onCheckDelivery = {},
                    onSendAgain = { sentAgain++ },
                    onRetry = {},
                    onPullBack = {},
                    onCancel = {},
                    onDismiss = {},
                    onCopy = {},
                )
            }
        }
        compose.onNodeWithText("Send again").assertIsNotEnabled()
        assertEquals(0, sentAgain)
    }

    @Test fun deliveredInlineSteerHidesCard() {
        compose.setContent {
            VerdeTheme {
                FollowupCard(
                    f = followup(state = "sent_inline", delivery = "accepted", paused = false),
                    kind = EventFollowupSubmitKind.steer,
                    busy = false,
                    sendPending = false,
                    onCheckDelivery = {},
                    onSendAgain = {},
                    onRetry = {},
                    onPullBack = {},
                    onCancel = {},
                    onDismiss = {},
                    onCopy = {},
                )
            }
        }
        compose.onNodeWithTag(COMPOSER_FOLLOWUP).assertDoesNotExist()
    }
}
