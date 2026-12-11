package dev.verdeai.app

import android.app.Notification
import android.app.NotificationManager
import android.content.Intent
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.SecureStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** A Live call carries on in the background like a phone call. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class LiveCallServiceTest {
    @get:Rule val compose = createComposeRule()
    private val context = ApplicationProvider.getApplicationContext<android.app.Application>()

    @After fun reset() { LiveCalls.hangUp = {} }

    /** End then Start: the ending call's late clean-up must not stop the new call's service. */
    @Test fun aStaleEndingKeepsTheNewerCall() {
        val first = LiveCalls.started(context, "Moss")
        var second: Long? = null
        try {
            val firstIntent = shadowOf(context).nextStartedService
            assertEquals(LiveCallService::class.java.name, firstIntent.component?.className)
            assertEquals(first, firstIntent.getLongExtra(LiveCallService.EXTRA_TOKEN, LiveCallService.NO_TOKEN))
            second = LiveCalls.started(context, "Moss")
            LiveCalls.ended(context, first)
            assertTrue(LiveCalls.active.value)
            assertNullStop()
            LiveCalls.ended(context, second)
            // Repeat ended() for the same token is idempotent.
            LiveCalls.ended(context, second)
            second = null
            assertFalse(LiveCalls.active.value)
            assertEquals(LiveCallService::class.java.name, shadowOf(context).nextStoppedService.component?.className)
            assertNullStop()
        } finally {
            LiveCalls.ended(context, first)
            if (second != null) LiveCalls.ended(context, second)
        }
    }

    private fun assertNullStop() = assertEquals(null, shadowOf(context).nextStoppedService)

    @Test fun ongoingCallNotificationReturnsToTheCallAndHangsUp() {
        var hungUp = 0
        LiveCalls.hangUp = { hungUp++ }
        val controller = Robolectric.buildService(LiveCallService::class.java,
            Intent(context, LiveCallService::class.java).putExtra(LiveCallService.EXTRA_NAME, "Moss")).create().startCommand(0, 1)
        val shadow = shadowOf(controller.get())
        val notification = shadow.lastForegroundNotification
        assertNotNull(notification)
        assertEquals(Notification.CATEGORY_CALL, notification.category)
        assertTrue(notification.flags and Notification.FLAG_ONGOING_EVENT != 0)
        // Call style: the companion as the caller, the platform's ongoing-call look and Hang up button.
        assertEquals("Moss", notification.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        assertTrue(notification.extras.getString(Notification.EXTRA_TEMPLATE).orEmpty().endsWith("CallStyle"))
        assertNotNull(notification.contentIntent)
        // Hang up from the notification ends the call, removes the foreground notification and stops the service.
        controller.withIntent(Intent(context, LiveCallService::class.java).setAction(LiveCallService.ACTION_HANG_UP)).startCommand(0, 2)
        assertEquals(1, hungUp)
        assertTrue(shadow.isForegroundStopped)
        assertTrue(shadow.notificationShouldRemoved)
        assertTrue(shadow.isStoppedBySelf)
    }

    /**
     * Regression: End can run before Android delivers the queued startForegroundService() intent.
     * The late onStartCommand() must satisfy Android 12+'s FGS contract, then immediately remove
     * the ongoing notification and stop the service instead of leaving the mic notification stuck up.
     */
    @Test fun endedBeforeOnStartCommandClearsNotificationAndStopsSelf() {
        val token = LiveCalls.started(context, "Moss")
        val startIntent = shadowOf(context).nextStartedService
        assertNotNull(startIntent)
        assertEquals(token, startIntent.getLongExtra(LiveCallService.EXTRA_TOKEN, LiveCallService.NO_TOKEN))
        LiveCalls.ended(context, token)
        assertFalse(LiveCalls.active.value)
        assertEquals(LiveCallService::class.java.name, shadowOf(context).nextStoppedService.component?.className)

        // Late delivery of the stale start intent after End already ran: startForeground() satisfies
        // Android 12+'s FGS contract and stopForeground(STOP_FOREGROUND_REMOVE) immediately clears it.
        val controller = Robolectric.buildService(LiveCallService::class.java, startIntent).create().startCommand(0, 1)
        val shadow = shadowOf(controller.get())
        assertNull("Foreground notification must be cleared immediately", shadow.lastForegroundNotification)
        assertTrue("Foreground state must be stopped immediately", shadow.isForegroundStopped)
        assertTrue("Foreground notification must be removed", shadow.notificationShouldRemoved)
        assertTrue("Service must stop itself immediately", shadow.isStoppedBySelf)
        val nm = context.getSystemService(NotificationManager::class.java)
        assertNull(shadowOf(nm).getNotification(LiveCallService.NOTIFICATION_ID))
    }

    /** End then immediate Start: a stale start intent for call 1 must not tear down active call 2. */
    @Test fun staleStartIntentDoesNotStopNewerActiveCall() {
        val first = LiveCalls.started(context, "Moss")
        val firstIntent = shadowOf(context).nextStartedService
        LiveCalls.ended(context, first)
        val second = LiveCalls.started(context, "Juniper")
        try {
            val controller = Robolectric.buildService(LiveCallService::class.java, firstIntent).create().startCommand(0, 1)
            val shadow = shadowOf(controller.get())
            assertFalse(shadow.isForegroundStopped)
            assertFalse(shadow.isStoppedBySelf)
            assertEquals("Juniper", shadow.lastForegroundNotification.extras.getCharSequence(Notification.EXTRA_TITLE).toString())
        } finally {
            LiveCalls.ended(context, second)
        }
    }

    @Test fun actionStopAndOnDestroyRemoveForegroundNotification() {
        val token = LiveCalls.started(context, "Moss")
        val startIntent = shadowOf(context).nextStartedService
        try {
            val controller = Robolectric.buildService(LiveCallService::class.java, startIntent).create().startCommand(0, 1)
            val shadow = shadowOf(controller.get())
            assertFalse(shadow.isForegroundStopped)
            controller.withIntent(Intent(context, LiveCallService::class.java).setAction(LiveCallService.ACTION_STOP)).startCommand(0, 2)
            assertTrue(shadow.isForegroundStopped)
            assertTrue(shadow.notificationShouldRemoved)
            assertTrue(shadow.isStoppedBySelf)
        } finally {
            LiveCalls.ended(context, token)
        }

        val token2 = LiveCalls.started(context, "Moss")
        val startIntent2 = shadowOf(context).nextStartedService
        try {
            val controller = Robolectric.buildService(LiveCallService::class.java, startIntent2).create().startCommand(0, 1)
            val shadow = shadowOf(controller.get())
            controller.destroy()
            assertTrue(shadow.isForegroundStopped)
            assertTrue(shadow.notificationShouldRemoved)
            val nm = context.getSystemService(NotificationManager::class.java)
            assertNull(shadowOf(nm).getNotification(LiveCallService.NOTIFICATION_ID))
        } finally {
            LiveCalls.ended(context, token2)
        }
    }

    /** Swiping verde away from Recents ends the call and clears the foreground notification. */
    @Test fun closingVerdeFromRecentsEndsTheCall() {
        var hungUp = 0
        LiveCalls.hangUp = { hungUp++ }
        val controller = Robolectric.buildService(LiveCallService::class.java,
            Intent(context, LiveCallService::class.java).putExtra(LiveCallService.EXTRA_NAME, "Moss")).create().startCommand(0, 1)
        val shadow = shadowOf(controller.get())
        controller.get().onTaskRemoved(null)
        assertEquals(1, hungUp)
        assertTrue(shadow.isForegroundStopped)
        assertTrue(shadow.notificationShouldRemoved)
        assertTrue(shadow.isStoppedBySelf)
    }

    /**
     * In-app End button (LivePanel "End" and LiveVoice.stop()) must end LiveCalls synchronously
     * and stop LiveCallService immediately, even if called right after start() before the
     * conversation coroutine runs.
     */
    @Test fun inAppEndClearsLiveCallsAndServiceImmediately() {
        val signals = object : AppSignals {
            override val foreground: StateFlow<Boolean> = MutableStateFlow(true)
            override val network: StateFlow<NetworkState> = MutableStateFlow(NetworkState(true, "n"))
        }
        val store = object : SecureStore {
            override suspend fun get(key: String): String? = null
            override suspend fun put(key: String, value: String) {}
            override suspend fun delete(key: String) {}
        }
        val hosts = HostsModel(store, signals) { error("no host expected") }
        val browse = MutableStateFlow(BrowseState())
        val companion = CompanionModel(hosts, browse)
        val live = LiveVoice(context, hosts, browse, companion)
        try {
            // Drain any unrelated service intents before starting.
            while (shadowOf(context).nextStartedService != null) {}
            while (shadowOf(context).nextStoppedService != null) {}

            live.start()
            assertTrue(live.ui.value.active)
            assertTrue(LiveCalls.active.value)
            val started = shadowOf(context).nextStartedService
            assertNotNull(started)
            assertEquals(LiveCallService::class.java.name, started.component?.className)

            // Render LivePanel and tap the in-app "End" button.
            compose.setContent {
                VerdeTheme { LivePanel(live, "Moss") }
            }
            compose.onNodeWithText("End").performClick()
            compose.waitForIdle()

            assertFalse("LiveUi must be Off after End", live.ui.value.active)
            assertFalse("LiveCalls.active must clear synchronously on End", LiveCalls.active.value)
            assertEquals(LiveCallService::class.java.name, shadowOf(context).nextStoppedService?.component?.className)

            // Even if Android delivers the startForegroundService intent late, it tears down cleanly.
            val controller = Robolectric.buildService(LiveCallService::class.java, started).create().startCommand(0, 1)
            val shadow = shadowOf(controller.get())
            assertTrue(shadow.isForegroundStopped)
            assertTrue(shadow.notificationShouldRemoved)
            assertTrue(shadow.isStoppedBySelf)
        } finally {
            live.stop()
        }
    }

    @Test fun cancelledLiveMicRefusesToStart() {
        val mic = LiveMic(24_000) { _, _ -> }
        mic.cancel()
        assertFalse(mic.start())
        mic.stop()
    }

    @Test fun aCallKeepsHostConnectionsInTheForeground() = runBlocking {
        val front = MutableStateFlow(true)
        val base = object : AppSignals {
            override val foreground: StateFlow<Boolean> = front
            override val network: StateFlow<NetworkState> = MutableStateFlow(NetworkState(true, "n"))
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val signals = CallAwareSignals(base, scope)
        val call = LiveCalls.started(context, "Moss")
        try {
            front.value = false
            assertTrue(withTimeout(1_000) { signals.foreground.first { it } })
            LiveCalls.ended(context, call)
            assertFalse(withTimeout(1_000) { signals.foreground.first { !it } })
        } finally {
            LiveCalls.ended(context, call)
            scope.cancel()
        }
    }
}
