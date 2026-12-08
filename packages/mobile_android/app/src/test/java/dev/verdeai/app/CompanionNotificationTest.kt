package dev.verdeai.app

import android.Manifest
import android.app.Application
import android.app.Notification
import androidx.core.app.NotificationCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.PushNotification
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** Companion pushes as messaging-style notifications with the companion's avatar. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class CompanionNotificationTest {
    private val context: Application = ApplicationProvider.getApplicationContext()

    private fun model(title: String = "Fix the build") = PushNotification(api_version = 1, opened = true, update_required = false, error = null,
        host_id = "a", workspace_id = "verde-companions", thread_id = "th", turn_id = "tu", kind = "completed", attention = null,
        channel = "completed", title = title, body = "Done: the build is green.", deep_link = "verde://thread", actions = listOf("open"),
        dedupe_key = "d1", duplicate = false)

    @Before fun setUp() { shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS) }

    // Real bitmaps: the avatar is drawn offscreen.
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    @Test fun aCompanionPushBecomesAMessageFromItsPersonWithTheAvatar() {
        val model = model("Juniper \u00b7 Fix CI")
        recordPushCompanion(model, """{"companion":{"id":"cmp_1","name":"Juniper","look":"moss","crew":{"title":"Fix CI"}}}""")
        val notification = PushNotifier(context).build(model, hideContent = false)
        val style = NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(notification)
        assertNotNull(CompanionAvatarBitmaps.lastFailure?.stackTraceToString(), style)
        val message = style!!.messages.single()
        assertEquals("Juniper", message.person!!.name.toString())
        assertNotNull(message.person!!.icon)
        assertEquals("Done: the build is green.", message.text.toString())
        assertEquals("Juniper · Fix CI", style.conversationTitle.toString())
        assertNotNull(notification.getLargeIcon())
        assertEquals(companionShortcutId("a", "cmp_1"), notification.shortcutId)
        assertTrue(ShortcutManagerCompat.getDynamicShortcuts(context).any { it.id == companionShortcutId("a", "cmp_1") && it.shortLabel == "Juniper" })
    }

    @Test fun otherPushesAndHiddenContentStayPlain() {
        val plain = PushNotifier(context).build(model("Plain chat"), hideContent = false)
        assertNull(NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(plain))
        val locked = model("Locked")
        recordPushCompanion(locked, """{"companion":{"id":"cmp_1","name":"Juniper"}}""")
        val hidden = PushNotifier(context).build(locked, hideContent = true)
        assertNull(NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(hidden))
        assertEquals("verde", hidden.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
    }
}
