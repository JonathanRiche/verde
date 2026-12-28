package dev.verdeai.app

import androidx.lifecycle.ViewModel
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import java.util.UUID

internal data class BrowseState(
    val hostId: String? = null,
    val row: HostRow? = null,
    val home: HomeView? = null,
    val workspaces: WorkspacesView? = null,
    /** Non-null while the warm-start cache is shown instead of this session's live projection. */
    val savedAtMs: Long? = null,
    val refreshing: Boolean = false,
    val networkAvailable: Boolean = true,
    val fatal: Boolean = false,
    val hasSynced: Boolean = false,
    /** The core's attention view: `needs_you` / `needs` are the only "needs you" source. */
    val attention: AttentionView? = null,
) {
    val host get() = row?.view
    val hasData get() = home != null || workspaces != null
}

/**
 * Screen state for the selected host only. Projections come from that host's core
 * (`home` / `workspaces` queries); this class never merges hosts or calls the daemon.
 */
internal class BrowseModel(
    private val hosts: HostsModel,
    private val cache: ViewCache? = null,
    private val signals: AppSignals? = null,
    private val wallClock: () -> Long = System::currentTimeMillis,
    private val saveIntervalMs: Long = 5_000,
) : ViewModel() {
    private data class MemorySnapshot(
        val home: HomeView,
        val workspaces: WorkspacesView,
        val attention: AttentionView?,
        val savedAtMs: Long,
        val fromLive: Boolean,
    )

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutableState = MutableStateFlow(BrowseState())
    val state = mutableState.asStateFlow()
    private val memoryCache = mutableMapOf<String, MemorySnapshot>()
    private val syncedHosts = mutableSetOf<String>()
    private val pendingDiskSaves = mutableMapOf<String, CachedViews>()
    private val saveJobs = mutableMapOf<String, Job>()
    private val lastDiskSaveNs = mutableMapOf<String, Long>()
    private val lastDiskViews = mutableMapOf<String, CachedViews>()
    private var switchGeneration = 0L
    private var observeJob: Job? = null
    private var refreshJob: Job? = null
    private var observedAnyHost = false
    private var lastHostId: String? = null

    init {
        scope.launch {
            combine(hosts.state.map { it.active }.distinctUntilChanged(), hosts.sessionVersions) { active, versions ->
                active to (active?.let { versions[it] } ?: 0)
            }.distinctUntilChanged().collect { (id, _) -> switchHost(id) }
        }
        scope.launch {
            hosts.state.collect { value ->
                val validIds = value.rows.mapTo(mutableSetOf()) { it.saved.id }
                value.rows.forEach { row ->
                    if (row.view?.auth_state in HostsModel.WIPED) clearHostMemory(row.saved.id)
                }
                (memoryCache.keys - validIds).forEach(::clearHostMemory)
                (syncedHosts - validIds).forEach(syncedHosts::remove)
                mutableState.update { it.copy(row = value.rows.find { row -> row.saved.id == it.hostId }) }
            }
        }
        signals?.let { source ->
            scope.launch {
                source.network.collect { network ->
                    mutableState.update { it.copy(networkAvailable = network.available) }
                }
            }
        }
    }

    private fun clearHostMemory(id: String) {
        memoryCache.remove(id)
        syncedHosts.remove(id)
        pendingDiskSaves.remove(id)
        lastDiskSaveNs.remove(id)
        lastDiskViews.remove(id)
        saveJobs.remove(id)?.cancel()
    }

    private fun switchHost(id: String?) {
        val generation = ++switchGeneration
        val isSwitch = observedAnyHost && id != lastHostId
        observedAnyHost = true
        lastHostId = id
        observeJob?.cancel()
        refreshJob?.cancel()

        val networkAvailable = signals?.network?.value?.available ?: mutableState.value.networkAvailable
        if (id == null) {
            mutableState.value = BrowseState(hostId = null, networkAvailable = networkAvailable)
            return
        }

        val row = hosts.state.value.rows.find { it.saved.id == id }
        val auth = row?.view?.auth_state
        val initial = if (auth in HostsModel.WIPED) {
            clearHostMemory(id)
            BrowseState(hostId = id, row = row, networkAvailable = networkAvailable)
        } else {
            val liveCore = hosts.currentCoreOrNull(id)
            val snap = liveCore?.shared?.value
            val liveView = snap?.hosts?.data?.items?.firstOrNull()
            val liveHome = snap?.home?.data
            val liveWorkspaces = snap?.workspaces?.data
            val liveAttention = snap?.attention?.data
            val liveReady = liveView?.auth_state == "paired" && liveView.sync_state == "ready" &&
                (liveHome != null || liveWorkspaces != null)
            val liveInPlaceRefresh = liveView?.auth_state == "paired" && id in syncedHosts &&
                liveView.sync_state == "loading" &&
                (liveWorkspaces?.items?.isNotEmpty() == true || liveHome?.items?.isNotEmpty() == true)
            val mem = memoryCache[id]
            when {
                liveReady -> {
                    syncedHosts.add(id)
                    if (liveHome != null && liveWorkspaces != null) {
                        rememberLive(id, liveHome, liveWorkspaces, liveAttention)
                    }
                    BrowseState(
                        hostId = id, row = row, home = liveHome, workspaces = liveWorkspaces,
                        attention = liveAttention, savedAtMs = null, networkAvailable = networkAvailable,
                        hasSynced = true,
                    )
                }
                liveInPlaceRefresh -> BrowseState(
                    hostId = id, row = row, home = liveHome, workspaces = liveWorkspaces,
                    attention = liveAttention, savedAtMs = null, networkAvailable = networkAvailable,
                    hasSynced = true,
                )
                mem != null -> BrowseState(
                    hostId = id, row = row, home = mem.home, workspaces = mem.workspaces,
                    attention = if (mem.fromLive) mem.attention else null,
                    savedAtMs = mem.savedAtMs, networkAvailable = networkAvailable, hasSynced = false,
                )
                else -> BrowseState(hostId = id, row = row, networkAvailable = networkAvailable)
            }
        }
        mutableState.value = initial
        observeJob = scope.launch { observe(id, generation, isSwitch, initial.hasData) }
    }

    private fun rememberLive(id: String, home: HomeView, workspaces: WorkspacesView, attention: AttentionView?) {
        val cleanHome = home.copy(loading = false, stale = false, error = null)
        val cleanWorkspaces = workspaces.copy(loading = false, stale = false, error = null)
        memoryCache[id] = MemorySnapshot(cleanHome, cleanWorkspaces, attention, wallClock(), fromLive = true)
    }

    private suspend fun observe(id: String, generation: Long, isSwitch: Boolean, hydrated: Boolean) = coroutineScope {
        fun active() = switchGeneration == generation && mutableState.value.hostId == id
        if (!hydrated) {
            val saved = cache?.load(id)
            if (!active()) return@coroutineScope
            if (saved != null && mutableState.value.row?.view?.auth_state !in HostsModel.WIPED && !mutableState.value.hasSynced) {
                memoryCache.putIfAbsent(id, MemorySnapshot(saved.home, saved.workspaces, null, saved.saved_at_ms, fromLive = false))
                mutableState.update {
                    if (!active() || it.hasSynced || it.hasData) it
                    else it.copy(home = saved.home, workspaces = saved.workspaces, attention = null, savedAtMs = saved.saved_at_ms)
                }
            }
        }
        val core = try { hosts.core(id) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        if (!active()) return@coroutineScope
        if (core == null) {
            mutableState.update { if (active()) it.copy(fatal = true) else it }
            return@coroutineScope
        }
        if (core.shared.value.attention == null || core.shared.value.hosts == null) {
            launch { try { core.refreshShared() } catch (e: CancellationException) { throw e } catch (_: Exception) { } }
        }
        // The cache stays visible until this session's core has synced once; afterwards the
        // core's own (possibly stale) projection is always at least as new as the cache.
        var synced = mutableState.value.hasSynced
        var autoWoke = false
        var wasOnline = mutableState.value.networkAvailable
        var wasForeground = signals?.foreground?.value ?: true
        val onlineFlow = signals?.network?.map { it.available }?.distinctUntilChanged() ?: flowOf(true)
        val foregroundFlow = signals?.foreground ?: flowOf(true)
        combine(core.shared, onlineFlow, foregroundFlow) { snap, online, fg -> Triple(snap, online, fg) }.collect { (snap, online, fg) ->
            if (!active()) return@collect
            if ((online && !wasOnline) || (fg && !wasForeground)) autoWoke = false
            wasOnline = online
            wasForeground = fg

            val view = snap.hosts?.data?.items?.firstOrNull()
            val home = snap.home?.data
            val workspaces = snap.workspaces?.data
            val attention = snap.attention?.data
            val auth = view?.auth_state
            if (auth in HostsModel.WIPED) {
                clearHostMemory(id)
                synced = false
                mutableState.update {
                    if (!active()) it
                    else it.copy(home = null, workspaces = null, attention = null, savedAtMs = null, hasSynced = false)
                }
                return@collect
            }
            if (view?.sync_state == "ready") {
                synced = true
                syncedHosts.add(id)
            }

            // Automatic host-switch / recovery path: match manual refresh by waking backoff,
            // recovering transient sync errors or idle unsynced cores, and refreshing returning
            // hosts in the background while their cached/live chats remain visible.
            val canWake = online && view != null && auth == "paired" &&
                view.lifecycle == Lifecycle.foreground && view.trust_proposal == null && !view.update_required
            if (canWake && !autoWoke) {
                val inBackoff = view.phase == "reconnecting" || view.retry_at_ms != null
                val recoverableFailure = (view.phase == "failed" || view.connection == "failed") &&
                    (view.error == null || view.error.code !in TERMINAL_HOST_ERRORS)
                val hasSyncError = home?.error != null || workspaces?.error != null
                val idleUnsynced = view.phase in setOf("ready", "disabled") && view.sync_state in setOf("empty", "stale")
                val returningRefresh = isSwitch && view.phase == "ready" && view.sync_state == "ready"
                if (inBackoff || recoverableFailure || hasSyncError || idleUnsynced || returningRefresh) {
                    autoWoke = true
                    val urgentWake = inBackoff || recoverableFailure || hasSyncError || idleUnsynced
                    launch {
                        // On an already live, healthy host, yield briefly so a cross-host thread tap's
                        // EventFocus (`chat.message.list` + `chat.turn.tail`) gets first use of the
                        // socket, core thread, and daemon store lock before background catalog refresh.
                        if (!urgentWake) withContext(Dispatchers.Default) { delay(400) }
                        if (!active()) return@launch
                        try {
                            core.send { n, w -> EventRetryConnection(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString()) }
                        } catch (e: CancellationException) { throw e }
                        catch (_: CoreInputRejected) { }
                        catch (_: Exception) {
                            mutableState.update { if (active()) it.copy(fatal = true) else it }
                        }
                    }
                }
            }

            // A background snapshot/catalog refresh must not replace the last complete
            // projection with an empty/loading one. Host selection and auth wipes reset it.
            if (synced && view?.sync_state == "loading" && mutableState.value.hasData) return@collect

            if (synced) {
                if (auth == "paired" && view?.sync_state == "ready" && home != null && workspaces != null) {
                    rememberLive(id, home, workspaces, attention)
                    scheduleDiskSave(id, home.copy(loading = false, stale = false, error = null),
                        workspaces.copy(loading = false, stale = false, error = null))
                }
                mutableState.update {
                    if (!active()) it
                    else it.copy(home = home, workspaces = workspaces, attention = attention, savedAtMs = null, hasSynced = true)
                }
            } else if (mutableState.value.savedAtMs == null) {
                // While cold-loading, keep attention null so an empty AttentionView never masks
                // fallback recents or misreports idle before the first snapshot arrives.
                val hasLiveProjection = view?.sync_state in setOf("ready", "stale") ||
                    workspaces?.items?.isNotEmpty() == true || home?.items?.isNotEmpty() == true
                mutableState.update {
                    if (!active()) it
                    else it.copy(
                        home = home,
                        workspaces = workspaces,
                        attention = if (hasLiveProjection) attention else null,
                        savedAtMs = null,
                        hasSynced = false,
                    )
                }
            } else {
                // Keep cached views visible, but propagate live sync errors so the Retry banner
                // appears if automatic recovery also fails.
                val homeErr = home?.error
                val wsErr = workspaces?.error
                mutableState.update {
                    if (!active() || it.savedAtMs == null) it
                    else it.copy(
                        home = it.home?.copy(error = homeErr),
                        workspaces = it.workspaces?.copy(error = wsErr),
                    )
                }
            }
        }
    }

    /** Persists outside [observeJob] so switching hosts never blocks on encrypted disk I/O. */
    private fun scheduleDiskSave(id: String, home: HomeView, workspaces: WorkspacesView) {
        val store = cache ?: return
        pendingDiskSaves[id] = CachedViews(saved_at_ms = wallClock(), home = home, workspaces = workspaces)
        if (saveJobs[id]?.isActive == true) return
        fun paired() = hosts.state.value.rows.find { it.saved.id == id }?.view?.auth_state == "paired"
        saveJobs[id] = scope.launch {
            while (true) {
                val next = pendingDiskSaves.remove(id) ?: break
                if (!paired()) break
                val lastNs = lastDiskSaveNs[id]
                if (lastNs != null && saveIntervalMs > 0) {
                    val elapsedMs = (System.nanoTime() - lastNs) / 1_000_000L
                    val wait = saveIntervalMs - elapsedMs
                    if (wait > 0) withContext(Dispatchers.Default) { delay(wait) }
                }
                // Pick up any fresher snapshot that arrived during the throttle delay.
                val latest = pendingDiskSaves.remove(id) ?: next
                if (!paired()) break
                // The same rows again only keep "saved data from …" honest.
                val saved = lastDiskViews[id]
                val savedNs = lastDiskSaveNs[id]
                if (saved != null && savedNs != null && saved.home == latest.home && saved.workspaces == latest.workspaces &&
                    (System.nanoTime() - savedNs) / 1_000_000L < RESAVE_INTERVAL_MS) continue
                // A copy that is refused (too large) is as expensive to make: it waits as well.
                lastDiskViews[id] = latest
                lastDiskSaveNs[id] = System.nanoTime()
                store.save(id, latest) { paired() }
            }
            saveJobs.remove(id)
        }
    }

    /**
     * Pull-to-refresh / Retry: `retry_connection` skips any reconnect backoff and, when the
     * connection is ready, re-reads the snapshot and thread catalog.
     */
    fun refresh() {
        if (refreshJob?.isActive == true) return
        val id = state.value.hostId ?: return
        if (state.value.fatal || state.value.row?.fatal == true) {
            hosts.retry(id)
            return
        }
        val generation = switchGeneration
        mutableState.update { it.copy(refreshing = true) }
        refreshJob = scope.launch {
            try {
                val core = hosts.core(id) ?: return@launch
                if (switchGeneration != generation) return@launch
                core.send { n, w -> EventRetryConnection(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString()) }
                withTimeoutOrNull(REFRESH_TIMEOUT_MS) {
                    core.shared.first { snap ->
                        val h = snap.hosts?.data?.items?.firstOrNull()
                        val home = snap.home?.data
                        home?.loading != true && h?.sync_state != "loading"
                    }
                }
            } catch (e: CancellationException) { throw e }
            catch (_: CoreInputRejected) { }
            catch (_: Exception) {
                mutableState.update { if (switchGeneration == generation && it.hostId == id) it.copy(fatal = true) else it }
            } finally {
                mutableState.update { if (switchGeneration == generation && it.hostId == id) it.copy(refreshing = false) else it }
            }
        }
    }

    override fun onCleared() { scope.cancel() }

    companion object {
        const val REFRESH_TIMEOUT_MS = 15_000L
        private const val RESAVE_INTERVAL_MS = 300_000L
        private val TERMINAL_HOST_ERRORS = setOf(
            "repair_required", "trust_denied", "exchange_uncertain",
            "stored_profile_invalid", "stored_credential_invalid",
            "update_required", "runtime_changed", "identity_rejected",
        )
    }
}
