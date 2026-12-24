package dev.verdeai.app

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * A Live call as the rest of the process sees it, so it can carry on like a phone call while verde
 * is in the background: [LiveCallService] keeps the process and microphone going with an
 * ongoing-call notification, and host connections stay open (see [CallAwareSignals]).
 */
internal object LiveCalls {
    private val mutableActive = MutableStateFlow(false)
    /** A call is connecting, live or reconnecting. */
    val active: StateFlow<Boolean> = mutableActive.asStateFlow()
    /** Ends the current call (the notification's Hang up, verde swiped away). Set by [LiveVoice]. */
    @Volatile var hangUp: () -> Unit = {}
    private var current = 0L
    private var activeName = ""

    /** A call started; returns its token for [ended]. Starts the service: verde is in front when a call starts. */
    fun started(context: Context, name: String): Long {
        val token = synchronized(this) {
            val next = ++current
            activeName = name
            mutableActive.value = true
            next
        }
        val intent = Intent(context, LiveCallService::class.java)
            .putExtra(LiveCallService.EXTRA_NAME, name)
            .putExtra(LiveCallService.EXTRA_TOKEN, token)
        // Without the service the call still works in front; it just stops when verde is left.
        try { ContextCompat.startForegroundService(context, intent) } catch (e: Exception) { Log.w(TAG, "live call service not started", e) }
        return token
    }

    /** The call with [token] ended; a newer call keeps the service. Idempotent for the same token. */
    fun ended(context: Context, token: Long) {
        val shouldStop = synchronized(this) {
            if (token != current) return
            val wasActive = mutableActive.value
            mutableActive.value = false
            activeName = ""
            wasActive
        }
        if (!shouldStop) return
        try { context.getSystemService(NotificationManager::class.java)?.cancel(LiveCallService.NOTIFICATION_ID) } catch (_: Exception) { }
        try { context.stopService(Intent(context, LiveCallService::class.java)) } catch (e: Exception) { Log.w(TAG, "live call service not stopped", e) }
    }

    internal fun isCurrent(token: Long): Boolean = synchronized(this) { mutableActive.value && token == current }

    internal fun currentName(): String = synchronized(this) { activeName }

    private const val TAG = "VerdeLive"
}

/**
 * Keeps a Live call going while verde is in the background: a microphone foreground service with a
 * call-style notification (tap returns to the call, Hang up ends it). Swiping verde away from Recents
 * ends the call; only leaving verde keeps it.
 */
class LiveCallService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_HANG_UP -> {
                LiveCalls.hangUp()
                stopForegroundAndRemove()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                stopForegroundAndRemove()
                stopSelf(startId)
                return START_NOT_STICKY
            }
        }
        if (intent == null) {
            if (!LiveCalls.active.value) {
                stopForegroundAndRemove()
                stopSelf(startId)
                return START_NOT_STICKY
            }
            val activeName = LiveCalls.currentName().ifBlank { "your companion" }
            if (!tryStartForeground(activeName)) {
                stopForegroundAndRemove()
                stopSelf(startId)
            }
            return START_NOT_STICKY
        }
        val token = intent.getLongExtra(EXTRA_TOKEN, NO_TOKEN)
        val name = intent.getStringExtra(EXTRA_NAME)?.ifBlank { null } ?: "your companion"
        if (token != NO_TOKEN && !LiveCalls.isCurrent(token)) {
            if (LiveCalls.active.value) {
                // A newer call already superseded this start intent; keep the foreground service up for it.
                val activeName = LiveCalls.currentName().ifBlank { name }
                if (!tryStartForeground(activeName)) {
                    stopForegroundAndRemove()
                    stopSelf(startId)
                }
                return START_NOT_STICKY
            }
            // This call already ended before onStartCommand ran. Satisfy Android 12+'s
            // startForegroundService() contract so the OS never throws
            // ForegroundServiceDidNotStartInTimeException, then immediately clear and stop.
            tryStartForeground(name)
            stopForegroundAndRemove()
            stopSelf(startId)
            return START_NOT_STICKY
        }
        if (!tryStartForeground(name)) {
            stopForegroundAndRemove()
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    /** verde was swiped away from Recents: closing it ends the call, like quitting a call app. */
    override fun onTaskRemoved(rootIntent: Intent?) {
        LiveCalls.hangUp()
        stopForegroundAndRemove()
        stopSelf()
    }

    override fun onDestroy() {
        stopForegroundAndRemove()
        super.onDestroy()
    }

    private fun tryStartForeground(name: String): Boolean = try {
        ServiceCompat.startForeground(this, NOTIFICATION_ID, notification(name), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        true
    } catch (e: Exception) {
        Log.w(TAG, "live call foreground notification not started", e)
        false
    }

    private fun stopForegroundAndRemove() {
        try { ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE) } catch (_: Exception) { }
        try { getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID) } catch (_: Exception) { }
    }

    private fun notification(name: String): android.app.Notification {
        channel(this)
        val open = PendingIntent.getActivity(this, 0,
            Intent(this, MainActivity::class.java).setFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val hangUp = PendingIntent.getService(this, 1, Intent(this, LiveCallService::class.java).setAction(ACTION_HANG_UP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val caller = Person.Builder().setName(name).setImportant(true).build()
        return NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle("Live with $name")
            .setContentText("Tap to return to the call")
            .setStyle(NotificationCompat.CallStyle.forOngoingCall(caller, hangUp))
            .setContentIntent(open)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setUsesChronometer(true)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            // Lock screen shows that a call is on, not who with.
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .build()
    }

    internal companion object {
        const val EXTRA_NAME = "name"
        const val EXTRA_TOKEN = "token"
        const val ACTION_HANG_UP = "dev.verdeai.app.LIVE_HANG_UP"
        const val ACTION_STOP = "dev.verdeai.app.LIVE_STOP"
        const val NO_TOKEN = 0L
        private const val CHANNEL = "live_call"
        internal const val NOTIFICATION_ID = 0x11CE
        private const val TAG = "VerdeLive"

        fun channel(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "Live calls", NotificationManager.IMPORTANCE_DEFAULT).apply {
                description = "A Live voice conversation that continues while you use other apps"
                setSound(null, null)
                enableVibration(false)
                setShowBadge(false)
            })
        }
    }
}

/**
 * The app's signals for host connections: a Live call counts as foreground, so the companion's tools
 * and transcript saving keep working while verde is in the background, as a call app's connection does.
 * A file download the system lets run in the background ([DownloadJobService]) does the same.
 * App lock and push still follow the real foreground.
 */
internal class CallAwareSignals(private val base: AppSignals, scope: CoroutineScope,
    downloads: StateFlow<Boolean> = MutableStateFlow(false)) : AppSignals {
    override val foreground: StateFlow<Boolean> = combine(base.foreground, LiveCalls.active, downloads) { front, call, download -> front || call || download }
        .stateIn(scope, SharingStarted.Eagerly, base.foreground.value || LiveCalls.active.value || downloads.value)
    override val network get() = base.network
}
