package dev.verdeai.app

import android.Manifest
import android.app.Application
import android.app.Notification
import android.content.Intent
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.PushNotification
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * R9.4: a notification shown as a companion opens that companion's chat (Companions tab), even
 * when it reports a crew child's completion; ordinary pushes keep their workspace/thread target.
 * Every tap path (foreground, background, cold start, onNewIntent) goes through the same
 * trampoline extras → [NotificationAction] → [ThreadLink] → route chain tested here.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
@org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
class NotificationRoutingTest {
    private val context: Application = ApplicationProvider.getApplicationContext()

    private fun model(ws: String, thread: String, title: String) = PushNotification(api_version = 1, opened = true,
        update_required = false, error = null, host_id = "h", workspace_id = ws, thread_id = thread, turn_id = "tu",
        kind = "completed", attention = null, channel = "completed", title = title, body = "Done.", deep_link = "verde://thread",
        actions = listOf("open"), dedupe_key = "d-$thread", duplicate = false)

    @Before fun setUp() { shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS) }

    /** The tapped notification's trampoline Intent, parsed as MainActivity's queue receives it. */
    private fun tap(notification: Notification): NotificationAction {
        val intent: Intent = shadowOf(notification.contentIntent).savedIntent
        return requireNotNull(NotificationIntents.parse(intent))
    }

    private fun route(action: NotificationAction) = notificationRoute(requireNotNull(notificationLink("h", action)))

    @Test fun aCompanionsOwnTurnOpensItsChat() {
        val push = model("verde-companions", "th_juniper", "Juniper")
        recordPushCompanion(push, """{"companion":{"id":"cmp_juniper","name":"Juniper","crew":false,
            "workspace_id":"verde-companions","thread_id":"th_juniper"},"target":"companion"}""")
        val action = tap(PushNotifier(context).build(push, hideContent = false))
        assertEquals("cmp_juniper", action.companionId)
        assertEquals(Routes.companion("cmp_juniper"), route(action))
    }

    @Test fun aCrewChildCompletionReportedToItsCompanionOpensTheCompanionNotTheChild() {
        // The Android repro: Juniper's avatar, but the payload's thread is the crew child.
        val push = model("ws", "astra-child", "Juniper · Astra review of companion memory map")
        recordPushCompanion(push, """{"companion":{"id":"cmp_juniper","name":"Juniper","crew":true,
            "workspace_id":"verde-companions","thread_id":"th_juniper"},"target":"companion"}""")
        val action = tap(PushNotifier(context).build(push, hideContent = false))
        assertEquals("cmp_juniper", action.companionId)
        // The child stays as secondary info for actions that act on it.
        assertEquals("ws", action.workspaceId)
        assertEquals("astra-child", action.threadId)
        assertEquals(Routes.companion("cmp_juniper"), route(action))
        assertNotEquals(Routes.thread("ws", "astra-child"), route(action))
    }

    @Test fun anOrdinaryThreadKeepsItsWorkspaceAndThread() {
        val action = tap(PushNotifier(context).build(model("ws", "plain", "Fix CI"), hideContent = false))
        assertNull(action.companionId)
        assertEquals(Routes.thread("ws", "plain"), route(action))
    }

    @Test fun appLockHidingContentStillRoutesToTheCompanion() {
        val push = model("ws", "child-2", "Juniper · Fix CI")
        recordPushCompanion(push, """{"companion":{"id":"cmp_juniper","name":"Juniper","crew":true}}""")
        val action = tap(PushNotifier(context).build(push, hideContent = true))
        assertEquals(Routes.companion("cmp_juniper"), route(action))
    }

    @Test fun extrasRoundTripAndBlankCompanionIsIgnored() {
        val with = NotificationIntents.intent(context, NotificationVerb.Open, "h", "ws", "t", null, "tag", 1, "cmp_1")
        assertEquals("cmp_1", NotificationIntents.parse(with)?.companionId)
        val blank = NotificationIntents.intent(context, NotificationVerb.Open, "h", "ws", "t", null, "tag", 1, " ")
        assertNull(NotificationIntents.parse(blank)?.companionId)
        val none = NotificationIntents.intent(context, NotificationVerb.Open, "h", "ws", "t", null, "tag", 1)
        assertNull(NotificationIntents.parse(none)?.companionId)
        // No thread: nothing to show (unchanged).
        assertNull(notificationLink("h", NotificationAction(NotificationVerb.Open, "h", null, null, null, "tag", 1, companionId = "cmp_1")))
    }
}
