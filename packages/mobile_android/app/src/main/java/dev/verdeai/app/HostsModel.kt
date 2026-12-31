package dev.verdeai.app

import androidx.lifecycle.ViewModel
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import java.util.UUID

@Serializable
internal data class SavedHost(
    val id: String,
    val label: String,
    val ownership: String = HostOwnership.UNCONFIRMED,
)
@Serializable
internal data class HostCatalog(val hosts: List<SavedHost>, val active: String?)
internal data class HostRow(val saved: SavedHost, val view: HostView? = null,
    val operation: Operation? = null, val busy: Boolean = false, val fatal: Boolean = false)
internal data class HostsState(val rows: List<HostRow> = emptyList(), val active: String? = null,
    val loading: Boolean = true, val busy: Boolean = false, val error: String? = null,
    val pairing: String? = null,
    val openLinkSlug: String? = null,
    val signIn: SignInOpen? = null,
    val pendingShare: ShareBatch? = null,
    val peerLinks: Map<String, List<PeerLinkSummary>> = emptyMap())

/** Owns platform host identities/selection only; every protocol action belongs to its core. */
internal class HostsModel(private val store: SecureStore,
    private val signals: AppSignals? = null,
    private val cache: ViewCache? = null,
    private val createHost: suspend (SavedHost) -> CoreHost) : ViewModel() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutableState = MutableStateFlow(HostsState())
    val state = mutableState.asStateFlow()
    private val sessions = linkedMapOf<String, PairingModel>()
    private val observers = mutableMapOf<String, Job>()
    private val operations = mutableMapOf<String, String>()
    private var catalog = HostCatalog(emptyList(), null)
    private var foreground = false
    private var network: NetworkState? = null
    private val opened = MutableStateFlow<Set<String>>(emptySet())
    private val mutableSessionVersions = MutableStateFlow<Map<String, Int>>(emptyMap())
    /** Increments whenever a host's core session is reopened so observers re-bind cleanly. */
    val sessionVersions: StateFlow<Map<String, Int>> = mutableSessionVersions.asStateFlow()
    private val lastAutoReopenMs = mutableMapOf<String, Long>()
    private var pendingLink: String? = null
    private var pendingSelection: Pair<String, () -> Unit>? = null
    private var selecting = false
    private var closed = false
    private val peerIntro = PeerIntroCoordinator(store, CorePeerIntroClient(::currentCoreOrNull))
    private var peerReconcileJob: Job? = null
    /**
     * Hosts being forgotten on this phone, removed from the catalog once the core confirms its local
     * deletes. A stale duplicate maps to the live entry that replaces it; an explicit Forget maps to null.
     */
    private val retiring = mutableMapOf<String, String?>()
    init {
        scope.launch {
            peerIntro.links.collect { links ->
                mutableState.update { it.copy(peerLinks = links) }
            }
        }
        // Read the current signals first so each new core gets start → network → foreground.
        signals?.let { source ->
            scope.launch { source.network.collect { network(it) } }
            scope.launch { source.foreground.collect { foreground(it) } }
        }
        load()
    }

    fun pairing(id: String): PairingModel? = sessions[id]
    // D-05 consumes projections from this handle; runtime data is never merged across hosts.
    suspend fun activeCore(): CoreHost? = state.value.active?.let { core(it) }
    /** Waits until the saved host's handle is opened; null once it has been removed. */
    suspend fun core(id: String): CoreHost? {
        opened.first { id in it || catalog.hosts.none { host -> host.id == id } }
        return sessions[id]?.coreHost()
    }
    /** Non-suspending handle lookup for already-opened hosts during host switching. */
    fun currentCoreOrNull(id: String): CoreHost? = sessions[id]?.currentCoreOrNull()

    fun load() {
        if (state.value.busy || closed) return
        mutableState.update { it.copy(busy=true, error=null) }
        scope.launch {
            try {
                val saved = store.get(CATALOG_KEY)
                val stored = saved?.let { CoreJson.decodeFromString<HostCatalog>(it) }
                    ?: HostCatalog(listOf(SavedHost("primary", DEFAULT_HOST_LABEL)), "primary")
                require(stored.hosts.size <= 32 && stored.hosts.map { it.id }.distinct().size == stored.hosts.size &&
                    stored.hosts.all { it.id.matches(Regex("[A-Za-z0-9_-]{1,128}")) && it.label.isNotBlank() } &&
                    (stored.active == null || stored.hosts.any { it.id == stored.active }))
                // Older catalogs can hold two entries with the same name (re-pairs were all "My host").
                val value = stored.copy(hosts = disambiguateHostLabels(stored.hosts))
                if (saved == null || value != stored) persist(value) else catalog=value
                mutableState.update { it.copy(rows=value.hosts.map(::HostRow), active=value.active, loading=false) }
                value.hosts.forEach(::open)
            } catch (_: Exception) {
                mutableState.update { it.copy(error="Could not load saved hosts. Unlock your phone and retry.") }
            } finally {
                mutableState.update { it.copy(busy=false) }
                if (!state.value.loading) pendingLink?.let { pendingLink=null; receiveLink(it) }
            }
        }
    }
    private fun open(saved: SavedHost) {
        if (sessions.containsKey(saved.id)) return
        val pairing = PairingModel { createHost(saved) }
        sessions[saved.id] = pairing
        network?.let(pairing::network)
        pairing.foreground(foreground)
        opened.update { it + saved.id }
        observers[saved.id] = scope.launch {
            var cleared = false
            launch { pairing.state.collect { value ->
                row(saved.id) { it.copy(view=value.host, fatal=value.fatal) }
                // Local removal or a missing credential retires this host's warm-start cache.
                val state = value.host?.auth_state
                if (state in WIPED && !cleared) { cleared=true; cache?.clear(saved.id) }
                else if (state == "paired") {
                    cleared=false
                    if (value.host?.phase == "ready") schedulePeerReconcile()
                }
                if (state == "signed_out" && saved.id in retiring) finishRetire(saved.id)
                else reconcileDuplicates()
            } }
            try { pairing.coreHost().operations.collect { value ->
                row(saved.id) { it.copy(operation=value?.data?.items?.find { op -> op.intent_id == operations[saved.id] }) }
            } }
            // Reopening or removing the host ends this observer; that isn't a failed connection.
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { row(saved.id) { it.copy(fatal=true) } }
        }
    }
    private fun reopen(id: String) {
        if (closed) return
        val saved = catalog.hosts.find { it.id == id } ?: return
        observers.remove(id)?.cancel()
        sessions.remove(id)?.dispose()
        operations.remove(id)
        opened.update { it - id }
        row(id) { it.copy(fatal = false, busy = false, operation = null) }
        open(saved)
        mutableSessionVersions.update { it + (id to ((it[id] ?: 0) + 1)) }
    }
    private fun recoverAllHosts() {
        if (closed || state.value.loading || !foreground) return
        val netAvailable = network?.available != false
        if (!netAvailable) return
        val nowMs = android.os.SystemClock.elapsedRealtime()
        for (row in state.value.rows) {
            val id = row.saved.id
            if (row.fatal) {
                val last = lastAutoReopenMs[id]
                if (last == null || nowMs - last >= AUTO_REOPEN_COOLDOWN_MS) {
                    lastAutoReopenMs[id] = nowMs
                    reopen(id)
                }
                continue
            }
            val view = row.view ?: continue
            if (view.auth_state != "paired" || view.trust_proposal != null || view.update_required) continue
            val inBackoff = view.phase == "reconnecting" || view.retry_at_ms != null
            val recoverableFailure = (view.phase == "failed" || view.connection == "failed") &&
                (view.error == null || view.error.code !in TERMINAL_HOST_ERRORS)
            if (inBackoff || recoverableFailure) {
                val session = sessions[id] ?: continue
                scope.launch {
                    try {
                        session.coreHost().send { n, w ->
                            EventRetryConnection(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString())
                        }
                    } catch (_: CoreInputRejected) { }
                    catch (_: Exception) {
                        val prev = lastAutoReopenMs[id]
                        if (prev == null || android.os.SystemClock.elapsedRealtime() - prev >= AUTO_REOPEN_COOLDOWN_MS) {
                            lastAutoReopenMs[id] = android.os.SystemClock.elapsedRealtime()
                            reopen(id)
                        }
                    }
                }
            }
        }
    }
    private fun row(id: String, change: (HostRow) -> HostRow) {
        mutableState.update { it.copy(rows=it.rows.map { row -> if (row.saved.id == id) change(row) else row }) }
    }
    private suspend fun persist(value: HostCatalog) {
        store.put(CATALOG_KEY, CoreJson.encodeToString(value))
        catalog=value
    }
    private fun catalogAction(block: suspend () -> Unit) {
        if (state.value.busy || state.value.loading || closed) return
        mutableState.update { it.copy(busy=true, error=null) }
        scope.launch {
            try { block() }
            catch (_: Exception) { mutableState.update { it.copy(error="Could not save hosts. Unlock your phone and retry.") } }
            finally { mutableState.update { it.copy(busy=false) } }
        }
    }
    fun select(id: String, onSelected: () -> Unit = {}) {
        if (state.value.loading || closed) return
        if (catalog.hosts.none { it.id == id }) return
        if (catalog.active == id && state.value.active == id && state.value.pairing == null) {
            onSelected()
            return
        }
        // Apply the in-memory host switch and navigate immediately; persist the catalog in order
        // off the UI path so encrypted disk writes never stall cross-host switching. If persisting
        // fails (e.g. locked keystore), roll active back to the last persisted host.
        val previousActive = catalog.active
        val nextCatalog = catalog.copy(active = id)
        catalog = nextCatalog
        mutableState.update { it.copy(active = id, pairing = null, busy = true, error = null) }
        onSelected()
        if (selecting) {
            // Latest selection wins so rapid A -> B -> A switches persist the final host.
            pendingSelection = id to {}
            return
        }
        selecting = true
        scope.launch {
            var lastSavedActive = previousActive
            var next: Pair<String, () -> Unit>? = id to {}
            try {
                while (next != null) {
                    val (targetId, _) = next
                    if (catalog.hosts.any { it.id == targetId }) {
                        store.put(CATALOG_KEY, CoreJson.encodeToString(catalog.copy(active = targetId)))
                        lastSavedActive = targetId
                    }
                    next = pendingSelection
                    pendingSelection = null
                }
            } catch (_: Exception) {
                pendingSelection = null
                catalog = catalog.copy(active = lastSavedActive)
                mutableState.update { it.copy(active = lastSavedActive, error = "Could not save hosts. Unlock your phone and retry.") }
            } finally {
                selecting = false
                mutableState.update { it.copy(busy = false) }
            }
        }
    }
    /** A phone-local nickname; keep the core, credentials and stable host identity intact. */
    fun rename(id: String, label: String, onRenamed: () -> Unit = {}) = catalogAction {
        val name = label.trim().take(128)
        if (name.isBlank()) {
            mutableState.update { it.copy(error="Enter a name for this machine.") }
            return@catalogAction
        }
        if (catalog.hosts.none { it.id == id }) return@catalogAction
        if (catalog.hosts.any { it.id != id && it.label.trim().equals(name, ignoreCase = true) }) {
            mutableState.update { it.copy(error="Another machine is already called $name.") }
            return@catalogAction
        }
        persist(catalog.copy(hosts=catalog.hosts.map { if (it.id == id) it.copy(label=name) else it }))
        row(id) { it.copy(saved=it.saved.copy(label=name)) }
        onRenamed()
    }
    fun add(label: String, link: String? = null, ownership: String = HostOwnership.UNCONFIRMED) = catalogAction {
        if (catalog.hosts.size >= 32) {
            mutableState.update { it.copy(error="Remove a host before adding another (32 host limit).") }
            return@catalogAction
        }
        val saved = SavedHost(
            UUID.randomUUID().toString(),
            uniqueHostLabel(label.trim().take(128).ifEmpty { defaultPairLabel(link, emptyList()) }, catalog.hosts.map { it.label }),
            HostOwnership.normalize(ownership),
        )
        persist(HostCatalog(catalog.hosts + saved, saved.id))
        mutableState.update { it.copy(rows=it.rows + HostRow(saved), active=saved.id, pairing=saved.id) }
        open(saved)
        link?.let { sessions[saved.id]?.receiveLink(it) }
    }
    /** Marks a host as owned (eligible for automatic peer introductions) or shared/guest. */
    fun setOwnership(id: String, ownership: String) = catalogAction {
        val normalized = HostOwnership.normalize(ownership)
        if (catalog.hosts.none { it.id == id }) return@catalogAction
        persist(catalog.copy(hosts=catalog.hosts.map { if (it.id == id) it.copy(ownership=normalized) else it }))
        row(id) { it.copy(saved=it.saved.copy(ownership=normalized)) }
        schedulePeerReconcile()
    }
    /** Explicitly retries or clears a prior peer revocation between two owned hosts. */
    fun reconnectPeer(sourceHostId: String, targetKey: String) {
        if (closed || state.value.loading) return
        scope.launch {
            try {
                peerIntro.reconcile(peerCandidates(), forceSourceHostId = sourceHostId, forceTargetKey = targetKey)
            } catch (_: Exception) {
            }
        }
    }
    private fun peerCandidates(): List<PeerHostCandidate> = state.value.rows.map { row ->
        val paired = row.view?.auth_state == "paired" && row.view.trust_proposal == null
        PeerHostCandidate(
            hostId = row.saved.id,
            label = row.saved.label,
            ownership = HostOwnership.normalize(row.saved.ownership),
            paired = paired,
            ready = paired && row.view?.phase == "ready",
        )
    }
    private fun schedulePeerReconcile() {
        if (closed || !foreground || state.value.loading) return
        val candidates = peerCandidates()
        if (candidates.count { it.ownership == HostOwnership.OWNED && it.paired } < 2) {
            if (state.value.peerLinks.isNotEmpty()) {
                peerReconcileJob?.cancel()
                peerReconcileJob = scope.launch { peerIntro.reconcile(candidates) }
            }
            return
        }
        peerReconcileJob?.cancel()
        peerReconcileJob = scope.launch {
            delay(150)
            if (!closed && foreground) {
                try { peerIntro.reconcile(peerCandidates()) } catch (_: Exception) {}
            }
        }
    }
    fun showOpenLink(slug: String?) { mutableState.update { it.copy(openLinkSlug = slug) } }
    /** A browser sign-in to show; [SignInModel] takes it from here. */
    fun showSignIn(target: SignInOpen?) { mutableState.update { it.copy(signIn = target) } }
    fun showPendingShare(batch: ShareBatch?) {
        val previous = mutableState.value.pendingShare
        if (previous != null && previous.id != batch?.id) previous.cleanup()
        mutableState.update { it.copy(pendingShare = batch) }
    }
    fun showPairing(id: String?) { mutableState.update { it.copy(pairing=id) } }
    fun receiveLink(link: String) {
        if (state.value.loading) { pendingLink=link; return }
        val id = state.value.pairing ?: state.value.active
        val model = sessions[id]
        if (model != null && !model.state.value.complete) {
            model.receiveLink(link)
            showPairing(id)
            // The first-launch slot is "My host"; name it after the machine it is pairing with.
            val current = catalog.hosts.find { it.id == id }
            if (current?.label == DEFAULT_HOST_LABEL) {
                val name = defaultPairLabel(link, catalog.hosts.filter { it.id != id }.map { it.label })
                if (name != DEFAULT_HOST_LABEL) rename(id!!, name)
            }
        } else add(defaultPairLabel(link, catalog.hosts.map { it.label }), link)
    }
    fun foreground(active: Boolean) {
        foreground=active
        sessions.values.forEach { it.foreground(active) }
        if (active) {
            recoverAllHosts()
            schedulePeerReconcile()
        }
    }
    fun network(state: NetworkState) {
        network=state
        sessions.values.forEach { it.network(state) }
        if (state.available) {
            recoverAllHosts()
            schedulePeerReconcile()
        }
    }
    fun signOut(id: String, forget: Boolean = false) = action(id) { core, intent ->
        core.send { n,w -> if (forget) EventForgetHost(now_ms=n, wall_time_ms=w, intent_id=intent, host_id=id)
            else EventSignOut(now_ms=n, wall_time_ms=w, intent_id=intent, host_id=id) }
    }
    fun retry(id: String) {
        val row = state.value.rows.find { it.saved.id == id } ?: return
        if (row.fatal) {
            reopen(id)
            return
        }
        action(id, reopenOnFailure = true) { core, intent ->
            core.send { n,w -> EventRetryConnection(now_ms=n, wall_time_ms=w, intent_id=intent) }
        }
    }
    private fun action(id: String, reopenOnFailure: Boolean = false, block: suspend (CoreHost, String) -> Unit) {
        val row = state.value.rows.find { it.saved.id == id } ?: return
        if (row.busy || row.operation?.state == "pending" || row.fatal) return
        val session = sessions[id] ?: return
        val intent = UUID.randomUUID().toString()
        operations[id]=intent
        row(id) { it.copy(busy=true, operation=null) }
        scope.launch {
            var reopened = false
            try { block(session.coreHost(), intent) }
            catch (_: CoreInputRejected) { mutableState.update { it.copy(error="This host is still loading or finishing an action. Try again shortly.") } }
            catch (_: Exception) {
                if (reopenOnFailure) {
                    reopened = true
                    reopen(id)
                } else {
                    row(id) { it.copy(fatal=true) }
                }
            }
            finally { if (!reopened) row(id) { it.copy(busy=false) } }
        }
    }
    /** Catalog removal is allowed only after the core confirms its secure-store deletes. */
    fun remove(id: String) = catalogAction {
        if (state.value.rows.find { it.saved.id == id }?.view?.auth_state != "signed_out") return@catalogAction
        val remaining = catalog.hosts.filterNot { it.id == id }
        val active = if (catalog.active == id) remaining.firstOrNull()?.id else catalog.active
        persist(HostCatalog(remaining, active))
        drop(id, active)
    }
    private suspend fun drop(id: String, active: String?) {
        retiring.remove(id)
        observers.remove(id)?.cancel()
        sessions.remove(id)?.dispose()
        opened.update { it - id }
        operations.remove(id)
        cache?.clear(id)
        mutableState.update { it.copy(rows=it.rows.filterNot { row -> row.saved.id == id }.map { row ->
                catalog.hosts.find { host -> host.id == row.saved.id }?.let { saved -> row.copy(saved = saved) } ?: row
            }, active=active,
            pairing=it.pairing?.takeUnless { pair -> pair == id }) }
    }
    /**
     * Re-pairing a host leaves the old entry for the same runtime behind with dead credentials. Forget
     * it locally (its credential is unusable or redundant) and fold it into the live entry, so the list
     * never shows two devices for one runtime.
     */
    private fun reconcileDuplicates() {
        if (closed || state.value.loading) return
        for (dup in staleDuplicateHosts(state.value.rows, catalog.active, state.value.pairing)) {
            if (dup.staleId in retiring) continue
            val session = sessions[dup.staleId] ?: continue
            retiring[dup.staleId] = dup.keeperId
            scope.launch {
                try {
                    session.coreHost().send { n, w ->
                        EventForgetHost(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(), host_id = dup.staleId)
                    }
                } catch (e: CancellationException) { throw e }
                // Still loading its stored records: the next state change tries again.
                catch (_: Exception) { retiring.remove(dup.staleId) }
            }
        }
    }
    /**
     * "Forget this host": removes the pairing from this phone only. The core deletes its credential,
     * host trust and cached data without contacting the host (which may keep listing this phone until
     * it is revoked on the desktop), then the entry leaves the catalog. Works offline.
     */
    fun forget(id: String) {
        if (closed || state.value.loading) return
        val row = state.value.rows.find { it.saved.id == id } ?: return
        if (row.view?.auth_state == "signed_out") { remove(id); return }
        if (row.fatal || row.busy || row.view?.auth_state == "signing_out" || id in retiring) return
        val session = sessions[id] ?: return
        retiring[id] = null
        scope.launch {
            try {
                session.coreHost().send { n, w ->
                    EventForgetHost(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(), host_id = id)
                }
            } catch (e: CancellationException) { throw e }
            catch (_: CoreInputRejected) {
                retiring.remove(id)
                mutableState.update { it.copy(error = "This host is still loading or finishing an action. Try again shortly.") }
            } catch (_: Exception) {
                retiring.remove(id)
                row(id) { it.copy(fatal = true) }
            }
        }
    }
    /** The core confirmed the entry's local deletes: drop it and hand its place to the keeper, if any. */
    private fun finishRetire(id: String) {
        if (id !in retiring) return
        val keeperId = retiring[id]
        scope.launch {
            state.first { !it.busy && !it.loading || closed }
            if (closed || catalog.hosts.none { it.id == id }) return@launch
            mutableState.update { it.copy(busy = true) }
            try {
                val stale = catalog.hosts.first { it.id == id }
                val staleOrigin = state.value.rows.find { it.saved.id == id }?.view?.https_url
                val keeperOrigin = state.value.rows.find { it.saved.id == keeperId }?.view?.https_url
                val remaining = catalog.hosts.filterNot { it.id == id }
                val hosts = remaining.map { host ->
                    if (host.id != keeperId) host
                    else host.copy(label = uniqueHostLabel(mergedHostLabel(host.label, keeperOrigin, stale.label, staleOrigin),
                        remaining.filter { it.id != keeperId }.map { it.label }))
                }
                val active = if (catalog.active == id) keeperId.takeIf { k -> hosts.any { it.id == k } } ?: hosts.firstOrNull()?.id else catalog.active
                persist(HostCatalog(hosts, active))
                drop(id, active)
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) {
                retiring.remove(id)
                mutableState.update { it.copy(error = "Could not save hosts. Unlock your phone and retry.") }
            } finally {
                mutableState.update { it.copy(busy = false) }
            }
        }
    }
    override fun onCleared() {
        closed=true
        pendingLink=null
        sessions.values.forEach { it.dispose() }
        scope.cancel()
    }
    companion object {
        const val CATALOG_KEY = "android/1/hosts"
        const val AUTO_REOPEN_COOLDOWN_MS = 10_000L
        val WIPED = setOf("unpaired", "signing_out", "signed_out")
        val TERMINAL_HOST_ERRORS = setOf(
            "repair_required", "trust_denied", "exchange_uncertain",
            "stored_profile_invalid", "stored_credential_invalid",
            "update_required", "runtime_changed", "identity_rejected",
        )
    }
}

internal fun hostStatus(row: HostRow): String = when {
    row.fatal -> "Connection unavailable — tap Retry"
    row.view == null || row.view.auth_state == "loading" -> "Loading"
    row.view.auth_state == "signed_out" -> "Signed out"
    row.view.auth_state == "signing_out" -> "Removing local data"
    row.view.auth_state == "repair_required" -> "Pair again — device authorization needs renewal"
    row.view.trust_proposal != null -> "Review host identity"
    row.view.update_required -> "Update required"
    row.view.auth_state == "unpaired" -> "Not paired"
    row.view.phase == "ready" -> "Connected"
    // A reconnect keeps the steady label until the core's notice (~2 s into a foreground outage).
    !row.view.connection_notice -> if (row.view.sync_state in setOf("ready", "stale")) "Connected" else "Connecting"
    row.view.connection == "failed" || row.view.connection == "reconnecting" -> "Unreachable — is Tailscale on?"
    row.view.connection == "offline" -> "Offline"
    else -> "Reconnecting"
}
