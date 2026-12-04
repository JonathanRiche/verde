package dev.verdeai.app

import android.Manifest
import android.app.Application
import android.app.Notification
import androidx.core.app.NotificationCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.CoreJson
import dev.verdeai.core.PushNotification
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** Companion pushes as messaging-style notifications with the companion's avatar. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
// Real bitmaps: the avatar is drawn offscreen.
@org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
class CompanionNotificationTest {
    private val context: Application = ApplicationProvider.getApplicationContext()

    private fun model(title: String = "Fix the build") = PushNotification(api_version = 1, opened = true, update_required = false, error = null,
        host_id = "a", workspace_id = "verde-companions", thread_id = "th", turn_id = "tu", kind = "completed", attention = null,
        channel = "completed", title = title, body = "Done: the build is green.", deep_link = "verde://thread", actions = listOf("open"),
        dedupe_key = "d1", duplicate = false)

    @Before fun setUp() { shadowOf(context).grantPermissions(Manifest.permission.POST_NOTIFICATIONS) }

    @Test fun parsesTheCompanionObjectLeniently() {
        fun parse(json: String) = parsePushCompanion(CoreJson.parseToJsonElement(json))
        val c = parse("""{"kind":"completed","companion":{"id":"cmp_1","name":"Juniper","look":"leo","shape":"cube","color":"#ff3b3b",
            "crew":{"title":"Fix CI","workspace_id":"w"},"future":1}}""")!!
        assertEquals(PushCompanion("cmp_1", "Juniper", "leo", "cube", "#ff3b3b", "Fix CI"), c)
        assertEquals("Juniper · Fix CI", c.title)
        assertEquals("Juniper", parse("""{"companion":{"id":"x","name":"Juniper","crew":"  "}}""")!!.title)
        assertEquals(AvatarSpec("cubby", "cube", "auto"), parse("""{"companion":{"id":"x","name":"Pip"}}""")!!.spec)
        assertNull(parse("""{"kind":"completed"}"""))
        assertNull(parse("""{"companion":{"name":"No id"}}"""))
        assertNull(parse("""{"companion":"cmp_1"}"""))
        // An unnamed companion reads as its look.
        assertEquals("Leo", PushCompanion("x", "", "leo").title)
    }

    @Test fun cacheKeysDifferByWhatTheAvatarWearsAndItsColours() {
        val palette = themeAvatarPalette(VerdePalette())
        val base = avatarCacheKey(AvatarSpec("cubby", "cube", "auto"), palette, 192)
        assertEquals(base, avatarCacheKey(AvatarSpec("cubby", "cube", "AUTO"), palette, 192))
        assertNotEquals(base, avatarCacheKey(AvatarSpec("cubby", "heart", "auto"), palette, 192))
        assertNotEquals(base, avatarCacheKey(AvatarSpec("leo", "cube", "auto"), palette, 192))
        assertNotEquals(base, avatarCacheKey(AvatarSpec("cubby", "cube", "#ff3b3b"), palette, 192))
        assertNotEquals(base, avatarCacheKey(AvatarSpec("cubby", "cube", "auto"), ORIGINAL_AVATAR_PALETTE, 192))
        // Unknown values key as their fallbacks.
        assertEquals(base, avatarCacheKey(AvatarSpec("dragon", "star", "auto"), palette, 192))
    }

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

    @Test fun theCompanionNameIsNeverDoubled() {
        assertEquals("Juniper", companionNotificationTitle("Juniper", "Juniper"))
        assertEquals("Juniper \u00b7 Fix CI", companionNotificationTitle("Juniper", "Juniper \u00b7 Fix CI"))
        assertEquals("Juniper: Fix the build", companionNotificationTitle("Juniper", "Fix the build"))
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
