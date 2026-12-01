package dev.verdeai.app

import android.util.Log
import dev.verdeai.core.SocketTrace
import dev.verdeai.core.TerminalTiming
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

/** Opt-in via adb setprop log.tag.VerdeConnection INFO; contains no user/host identifiers. */
internal object ConnectionDiagnostics {
    private const val TAG = "VerdeConnection"
    val enabled: Boolean get() = Log.isLoggable(TAG, Log.INFO)
    private fun log(value: String) { if (Log.isLoggable(TAG, Log.INFO)) Log.i(TAG, value) }
    fun core(value: String) = log(value)
    fun socket(value: SocketTrace) = log("socket=${value.socket} event=${value.event} age_ms=${value.ageMs} messages=${value.messages} code=${value.code} failure=${value.failure}")
    fun terminal(value: TerminalTiming) = log("terminal_stage=${value.stage} elapsed_ms=${value.elapsedMs}")
    fun observe(scope: CoroutineScope, signals: AppSignals, browse: BrowseModel) {
        scope.launch { signals.foreground.collect { log("foreground=$it") } }
        scope.launch {
            var previous: NetworkState? = null
            signals.network.collect {
                log("network_available=${it.available} route_changed=${previous != null && previous?.id != it.id}")
                previous = it
            }
        }
        scope.launch {
            browse.state.map { state ->
                val banner = browseBanner(state, System.currentTimeMillis())
                listOf(state.host?.phase == "ready", state.host?.sync_state == "ready", state.refreshing, state.savedAtMs != null,
                    state.host?.connection ?: "none", state.host?.connection_notice == true,
                    when { banner == null -> "none"; banner.slim -> "slim"; banner.error -> "error"; else -> "info" })
            }
                .distinctUntilChanged().collect {
                    log("ready=${it[0]} synced=${it[1]} refreshing=${it[2]} cached=${it[3]} connection=${it[4]} notice=${it[5]} banner=${it[6]}")
                }
        }
    }
}
