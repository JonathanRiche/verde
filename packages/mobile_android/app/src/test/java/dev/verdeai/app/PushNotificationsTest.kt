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
            actions = actions, dedupe_key = "d1", duplicate = false)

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
