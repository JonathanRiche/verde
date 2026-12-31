package dev.verdeai.app

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.PowerManager
import dev.verdeai.core.EventClientInfo
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.withTimeoutOrNull

/**
 * `device.client_info.v1`: the troubleshooting record a companion can read ("is my phone on the
 * latest build?", "why no notification?"). Only this allowlist leaves the phone: platform, app
 * version and build, OS version, model, locale and a few settings. Never tokens, credentials,
 * host addresses, clipboard or content. The core sanitizes it again and reports it only to hosts
 * that advertise the capability, and the gateway binds it to this device.
 */
internal data class ClientInfoRecord(
    val appVersion: String,
    val build: String,
    val osVersion: String,
    val deviceModel: String,
    val locale: String,
    val notificationPermission: String,
    val appLockEnabled: Boolean,
    val backgroundRestricted: Boolean?,
    val batteryOptimized: Boolean?,
    val companionBubble: Boolean,
) {
    fun event(nowMs: Long, wallTimeMs: Long) = EventClientInfo(now_ms = nowMs, wall_time_ms = wallTimeMs,
        platform = "android", app_version = appVersion, build = build, os_version = osVersion,
        device_model = deviceModel, locale = locale, notification_permission = notificationPermission,
        app_lock_enabled = appLockEnabled, background_restricted = backgroundRestricted,
        battery_optimized = batteryOptimized, companion_bubble = companionBubble)
}

/** Android has no "not asked" state of its own: before Verde's opt-in prompt, disabled reads as undecided. */
internal fun notificationPermission(allowed: Boolean, asked: Boolean): String = when {
    allowed -> "granted"
    asked -> "denied"
    else -> "not_determined"
}

internal fun clientInfoRecord(context: Context, appLockEnabled: Boolean, notificationsAllowed: Boolean,
                              notificationsAsked: Boolean): ClientInfoRecord {
    val app = context.applicationContext
    val activity = app.getSystemService(ActivityManager::class.java)
    val power = app.getSystemService(PowerManager::class.java)
    return ClientInfoRecord(
        appVersion = BuildConfig.VERSION_NAME,
        build = BuildConfig.VERSION_CODE.toString(),
        osVersion = "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})",
        deviceModel = Build.MODEL.orEmpty(),
        locale = Locale.getDefault().toLanguageTag(),
        notificationPermission = notificationPermission(notificationsAllowed, notificationsAsked),
        appLockEnabled = appLockEnabled,
        backgroundRestricted = activity?.isBackgroundRestricted,
        batteryOptimized = power?.let { !it.isIgnoringBatteryOptimizations(app.packageName) },
        companionBubble = !BubblePrefs.of(app).hidden,
    )
}

/**
 * Hands the current record to every paired host's core whenever Verde comes to the foreground or
 * the set of hosts changes; each core reports it once its connection is ready. Best effort: a
 * host that is gone or busy simply gets the next foreground's record.
 */
internal suspend fun observeClientInfo(foreground: StateFlow<Boolean>, hosts: HostsModel, record: () -> ClientInfoRecord) {
    combine(foreground, hosts.state.map { state -> state.rows.map { it.saved.id } }.distinctUntilChanged(),
        // A reopened session starts without the record.
        hosts.sessionVersions) { visible, ids, _ -> visible to ids }
        .collect { (visible, ids) ->
            if (!visible) return@collect
            val current = record()
            for (id in ids) {
                val core = withTimeoutOrNull(CLIENT_INFO_CORE_WAIT_MS) { hosts.core(id) } ?: continue
                try { core.send { n, w -> current.event(n, w) } } catch (e: CancellationException) { throw e } catch (_: Exception) {}
            }
        }
}

private const val CLIENT_INFO_CORE_WAIT_MS = 5_000L
