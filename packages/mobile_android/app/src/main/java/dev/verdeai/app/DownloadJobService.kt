package dev.verdeai.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.widget.Toast
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.util.concurrent.TimeUnit

/** Android 14's user-initiated data transfer: the system keeps verde's downloads running, visibly. */
internal object DownloadJobs {
    const val JOB_ID = 0xD0F1
    /** Before Android 14 a download pauses in the background and goes on when verde is opened. */
    val supported get() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE

    /**
     * Only after a tap on Download or Retry, with verde in front: neither Android nor Play allows this
     * job for anything else. If the system refuses, the download runs only while verde is open.
     */
    fun schedule(context: Context) {
        if (!supported) return
        try {
            // Scheduling again would restart the running job.
            if (!pending(context)) context.getSystemService(JobScheduler::class.java)?.schedule(info(context))
        } catch (_: Exception) { /* Not allowed right now: the download pauses when verde is left. */ }
    }

    /** The job runs, or the system will run it again once there is a network. */
    fun pending(context: Context) = supported && context.getSystemService(JobScheduler::class.java)?.getPendingJob(JOB_ID) != null

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    internal fun info(context: Context): JobInfo = JobInfo.Builder(JOB_ID, ComponentName(context, DownloadJobService::class.java))
        .setUserInitiated(true)
        .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
        .setEstimatedNetworkBytes(JobInfo.NETWORK_BYTES_UNKNOWN.toLong(), JobInfo.NETWORK_BYTES_UNKNOWN.toLong())
        .build()
}

/**
 * Runs while downloads have something to do and shows their progress. The transfer itself stays in the
 * host's connection; the job only keeps the process and network alive and counts as foreground for it.
 */
@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
class DownloadJobService : JobService() {
    private var scope: CoroutineScope? = null

    override fun onStartJob(params: JobParameters): Boolean {
        val app = application as? VerdeApplication ?: return false
        val center = app.downloads
        // Also when nothing is left to do: the system expects a notification from every such job.
        show(params, center)
        scope?.cancel()
        scope = MainScope().also { it.launch {
            center.ready()
            if (center.active.value && center.attached) { center.setBackground(true); DownloadNotices.clearPaused(app) }
            follow(params, app, center)
        } }
        return true
    }

    private suspend fun follow(params: JobParameters, app: VerdeApplication, center: DownloadCenter) {
        var received = -1L
        var moved = System.nanoTime()
        while (center.active.value && center.attached) {
            val running = center.items.value.values.filter { it.phase.running }
            val now = running.sumOf { it.received }
            if (now != received || app.signals.foreground.value) { received = now; moved = System.nanoTime() }
            // A host that stays away shouldn't hold the phone awake for hours.
            if (System.nanoTime() - moved > TimeUnit.MINUTES.toNanos(STALLED_MINUTES)) break
            show(params, center)
            try {
                running.mapNotNull { it.total }.takeIf { it.size == running.size && it.isNotEmpty() }?.let { updateEstimatedNetworkBytes(params, it.sum(), 0) }
                updateTransferredNetworkBytes(params, now, 0)
            } catch (_: Exception) { }
            delay(UPDATE_MS)
        }
        center.setBackground(false)
        // Stalled, verde was swiped away, or the system repeated the job in a new process, which has no
        // host connection until verde is opened.
        if (center.pausesInBackground) DownloadNotices.paused(this)
        jobFinished(params, false)
    }

    /** The host connection follows the phone's network by itself. */
    override fun onNetworkChanged(params: JobParameters) = Unit

    /**
     * Stopped by the system (network gone, too long). Every byte stays; the download goes on when verde
     * is open, or when the system runs the same job again. Stop in the system's list of active apps
     * never gets here: it kills the process, and [DownloadCenter] finds out at the next start.
     */
    override fun onStopJob(params: JobParameters): Boolean {
        scope?.cancel()
        scope = null
        val center = (application as? VerdeApplication)?.downloads ?: return false
        center.setBackground(false)
        return again(params.stopReason, center.active.value)
    }

    override fun onDestroy() {
        scope?.cancel()
        super.onDestroy()
    }

    private fun show(params: JobParameters, center: DownloadCenter) {
        val hidden = (application as? VerdeApplication)?.appLock?.state?.value?.settings?.enabled == true
        setNotification(params, DownloadNotices.PROGRESS_ID,
            DownloadNotices.progress(this, center.items.value.values.filter { it.phase.running }, hidden), JOB_END_NOTIFICATION_POLICY_REMOVE)
    }

    internal companion object {
        const val UPDATE_MS = 1_000L
        const val STALLED_MINUTES = 10L
        /** Never against the user's decision to stop it. */
        fun again(reason: Int, active: Boolean) = active && reason != JobParameters.STOP_REASON_USER && reason != JobParameters.STOP_REASON_CANCELLED_BY_APP
    }
}

/** The progress notification's Cancel. Not exported; only verde's own PendingIntent reaches it. */
class DownloadCancelReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        (context.applicationContext as? VerdeApplication)?.downloads?.cancelRunning()
    }
}

/** Download notifications and toasts. File names only, never paths; not even those while app lock is on. */
internal object DownloadNotices {
    const val PROGRESS_ID = 0xD0F1
    private const val RESULT_ID = 0xD0F2
    private const val CHANNEL = "downloads"

    private fun channel(context: Context) {
        context.getSystemService(NotificationManager::class.java)?.createNotificationChannel(
            NotificationChannel(CHANNEL, "Downloads", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Files being downloaded from your computer"
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
                setShowBadge(false)
            })
    }

    private fun builder(context: Context): NotificationCompat.Builder {
        channel(context)
        val open = PendingIntent.getActivity(context, 0,
            Intent(context, MainActivity::class.java).setFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        return NotificationCompat.Builder(context, CHANNEL).setSmallIcon(R.drawable.ic_notification)
            .setContentIntent(open).setOnlyAlertOnce(true).setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
    }

    fun progress(context: Context, running: List<FileDownload>, hidden: Boolean): Notification {
        val one = running.singleOrNull()
        val title = when {
            one != null && !hidden -> one.name
            running.size > 1 -> "Downloading ${running.size} files"
            else -> "Downloading a file"
        }
        val cancel = PendingIntent.getBroadcast(context, 1, Intent(context, DownloadCancelReceiver::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val total = running.mapNotNull { it.total }.takeIf { it.size == running.size }?.sum()?.takeIf { it > 0 }
        val received = running.sumOf { it.received }
        return builder(context).setContentTitle(title)
            .setContentText(one?.let(::downloadStatusText) ?: total?.let { downloadAmount(received, it) })
            .setProgress(1000, if (total == null) 0 else (received * 1000 / total).toInt(), total == null)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS).setOngoing(true).setSilent(true)
            .addAction(0, if (running.size > 1) "Cancel all" else "Cancel", cancel)
            .build()
    }

    fun paused(context: Context) {
        val notification = builder(context).setAutoCancel(true).setContentTitle("Download paused")
            .setContentText("Open verde to continue").setCategory(NotificationCompat.CATEGORY_STATUS).build()
        try { NotificationManagerCompat.from(context).notify(RESULT_ID, notification) } catch (_: SecurityException) { }
    }

    fun allowed(context: Context) = NotificationManagerCompat.from(context).areNotificationsEnabled()

    fun toast(context: Context, download: FileDownload) = Toast.makeText(context,
        if (download.phase == DownloadPhase.Saved) "Saved ${download.name}" else "Couldn't download ${download.name}", Toast.LENGTH_LONG).show()

    /** The download goes on: verde is open again, or the job is. */
    fun clearPaused(context: Context) = NotificationManagerCompat.from(context).cancel(RESULT_ID)

    /** Verde isn't in front. */
    fun ended(context: Context, download: FileDownload) {
        val saved = download.phase == DownloadPhase.Saved
        val hidden = (context.applicationContext as? VerdeApplication)?.appLock?.state?.value?.settings?.enabled == true
        val name = if (hidden) "The file" else download.name
        val notification = builder(context).setAutoCancel(true)
            .setContentTitle(if (saved) "Download finished" else "Download stopped")
            .setContentText(if (saved) "$name is saved" else "$name: ${download.message ?: "open it in verde to continue"}")
            .setStyle(NotificationCompat.BigTextStyle())
            .setCategory(if (saved) NotificationCompat.CATEGORY_STATUS else NotificationCompat.CATEGORY_ERROR)
            .build()
        try { NotificationManagerCompat.from(context).notify(download.id, RESULT_ID, notification) } catch (_: SecurityException) { }
    }
}

/** "12 MB of 94 MB · 13%". */
internal fun downloadAmount(received: Long, total: Long?): String = when {
    total == null || total <= 0 -> entrySize(received)
    else -> "${entrySize(received)} of ${entrySize(total)} · ${received * 100 / total}%"
}

/** One line on where a download stands; plain words, no numbers before the size is known. */
internal fun downloadStatusText(download: FileDownload): String {
    val amount = if (download.total != null) " · " + downloadAmount(download.received, download.total) else ""
    val waiting = when (download.waitingFor) {
        dev.verdeai.core.DownloadWaiting.network -> "Waiting for a network connection"
        dev.verdeai.core.DownloadWaiting.host -> "Waiting for the host"
        dev.verdeai.core.DownloadWaiting.app -> "Paused until verde is open"
        dev.verdeai.core.DownloadWaiting.queue -> "Waiting for other downloads"
        null -> null
    }
    return when (download.phase) {
        DownloadPhase.Waiting -> waiting ?: "Starting the download"
        DownloadPhase.Downloading -> "Downloading"
        DownloadPhase.Reconnecting -> waiting ?: "Reconnecting"
        DownloadPhase.Saving -> return "Saving the file"
        DownloadPhase.Saved -> return "Saved"
        DownloadPhase.Failed, DownloadPhase.SaveFailed -> return download.message ?: "Couldn't download the file"
    } + amount
}
