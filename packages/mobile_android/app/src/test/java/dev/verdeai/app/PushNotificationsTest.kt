package dev.verdeai.app

import android.Manifest
import android.app.Application
import android.app.Notification
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.PushNotification
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** D-14 Android notification building and active-thread suppression. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class PushNotificationsTest {
    private val context: Application = ApplicationProvider.getApplicationContext()

    private fun model(kind: String = "approval_pending", actions: List<String> = listOf("open", "approve", "deny", "reply"),
                      channel: String = "attention") =
        PushNotification(api_version = 1, opened = true, update_required = false, error = null, host_id = "a",
            workspace_id = "ws", thread_id = "th", turn_id = "tu", kind = kind, attention = "needs_approval",
            channel = channel, title = "Fix the build", body = "Run cargo test?", deep_link = "verde://thread",
            actions = actions, dedupe_key = "d1", duplicate = false, call_id = "1")

    @Before fun setUp() {
        shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        PushChannels.create(context)
    }

    @Test fun approvalNotificationRequiresAuthAndHidesContentOnTheLockScreen() {
        val notification = PushNotifier(context).build(model(), hideContent = false)
        assertEquals(PushChannels.ATTENTION, notification.channelId)
        assertEquals("Fix the build", notification.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertEquals("Run cargo test?", notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        assertEquals(Notification.VISIBILITY_PRIVATE, notification.visibility)
        val public = notification.publicVersion!!
        assertEquals("verde", public.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertEquals(PushNotifier.GENERIC_BODY, public.extras.getCharSequence(Notification.EXTRA_TEXT).toString())
        assertEquals(3, notification.actions.size)
        assertTrue(notification.actions.all { it.isAuthenticationRequired })
        val reply = notification.actions[2]
        assertEquals(NotificationIntents.REPLY_KEY, reply.remoteInputs.single().resultKey)
    }

    @Test fun approveAndDenyNameTheRequestTheyAnswer() {
        val notification = PushNotifier(context).build(model().copy(call_id = "2"), hideContent = false)
        for (action in notification.actions.take(2))
            assertEquals("2", NotificationIntents.parse(shadowOf(action.actionIntent).savedIntent)?.callId)
    }

    @Test fun approveIsOfferedOnlyWithTheWholeRequestOnScreen() {
        val notifier = PushNotifier(context)
        fun titles(model: PushNotification, hide: Boolean = false) = notifier.build(model, hide).actions.orEmpty().map { it.title.toString() }
        val whole = model(actions = listOf("open", "approve", "deny"))
        assertEquals(listOf("Approve", "Deny"), titles(whole))
        assertEquals(listOf("Deny", "Open"), titles(whole, hide = true))
        assertEquals(listOf("Deny", "Open"), titles(model(actions = listOf("open", "deny"))))
        // A host that names no request.
        assertEquals(emptyList<String>(), titles(model(actions = listOf("open")).copy(call_id = null)))
        assertEquals(emptyList<String>(), titles(whole.copy(call_id = null)))
    }

    @Test fun quickAnswersAreDistinctRequireUnlockAndRespectHiddenContent() {
        val push = model(kind = "input_needed", actions = listOf("open")).copy(question_id = "card", quick_answers = listOf(
            dev.verdeai.core.PushQuickAnswer("go", "yes", "Yes"),
            dev.verdeai.core.PushQuickAnswer("go", "no", "No"),
        ))
        val notifier = PushNotifier(context)
        val notification = notifier.build(push, hideContent = false)
        assertEquals(listOf("Yes", "No"), notification.actions.map { it.title })
        assertTrue(notification.actions.all { it.isAuthenticationRequired })
        assertNotEquals(notification.actions[0].actionIntent, notification.actions[1].actionIntent)
        assertNull(notification.publicVersion!!.actions)
        assertNull(notifier.build(push, hideContent = true).actions)
        val parsed = notification.actions.map { NotificationIntents.parse(shadowOf(it.actionIntent).savedIntent)!! }
        assertEquals(listOf(QuestionChoice("card", "go", "yes"), QuestionChoice("card", "go", "no")), parsed.map { it.choice })
        assertTrue(parsed.all { it.verb == NotificationVerb.Answer && it.threadId == "th" && it.turnId == "tu" })
    }

    @Test fun retiringAQuestionPreservesOtherHostsOtherQuestionsAndProtectedApprovals() {
        val system = context.getSystemService(android.app.NotificationManager::class.java)
        val notifier = PushNotifier(context)
        val card = model(kind = "input_needed", actions = listOf("open")).copy(question_id = "card")
        val keep = listOf(card.copy(host_id = "b"), card.copy(question_id = "another"), model())
        (keep + card).forEach { notifier.show(it, hideContent = false) }
        assertEquals(4, system.activeNotifications.size)
        notifier.cancelClosedQuestions("a", setOf("another"))
        assertEquals(keep.map(NotificationTags::of).toSet(), system.activeNotifications.map { it.tag }.toSet())
    }

    @Test fun hiddenContentShowsOnlyTheEventKind() {
        val notification = PushNotifier(context).build(model(kind = "completed", channel = "completed", actions = listOf("open")), hideContent = true)
        assertEquals(PushChannels.COMPLETED, notification.channelId)
        assertNotEquals("Fix the build", notification.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertFalse(notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString().contains("cargo"))
        assertNull(notification.actions)
    }

    @Test fun aPushForTheChatOnScreenIsNotShownButOthersAre() {
        val manager = shadowOf(context.getSystemService(android.app.NotificationManager::class.java))
        val notifier = PushNotifier(context)
        try {
            VisibleThread.tag = NotificationTags.thread("a", "ws", "th")
            notifier.show(model(kind = "completed", channel = "completed", actions = listOf("open")), hideContent = false)
            assertTrue(manager.allNotifications.isEmpty())
            VisibleThread.tag = NotificationTags.thread("a", "ws", "other")
            notifier.show(model(kind = "completed", channel = "completed", actions = listOf("open")), hideContent = false)
            assertEquals(1, manager.allNotifications.size)
        } finally {
            VisibleThread.tag = null
        }
    }
}
