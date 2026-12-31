package dev.verdeai.app

import android.content.Context
import androidx.compose.runtime.saveable.Saver
import androidx.compose.ui.graphics.Color
import androidx.lifecycle.ViewModel
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.json.decodeFromJsonElement
import java.util.UUID

/*
 * The one chat list across every paired device. Each device's rows come from that device's own
 * core projection (workspaces it permits plus its chat summaries and attention); nothing is merged
 * into another device's core, rows keep their (host, workspace, thread) identity and are never
 * deduplicated across devices. Each device loads, fails and refreshes on its own.
 */

/** One paired device's own projection. [cachedAtMs] is set while its warm cache stands in for a live sync. */
internal data class DeviceProjection(
    val hostId: String,
    val label: String,
    val row: HostRow? = null,
    val workspaces: WorkspacesView? = null,
    val attention: AttentionView? = null,
    val cachedAtMs: Long? = null,
    val synced: Boolean = false,
    val companions: CompanionView? = null,
    val questions: List<ChatQuestionCard> = emptyList(),
    val inbox: QuestionInbox? = null,
    val crewIndex: CompanionCrewIndexView? = null,
    /** What needs the user for all of this device's companions. */
    val needs: CompanionNeedsYouView? = null,
    /** Whether [questions] were read, and may be out of date. */
    val questionFeed: QuestionFeed = QuestionFeed(),
) {
    val view get() = row?.view
    /** Revoked, or waiting for a new trust decision: nothing of its companions or questions stays. */
    fun withoutAccess() = copy(companions = null, crewIndex = null, needs = null, questions = emptyList(), questionFeed = QuestionFeed())
    val hasData get() = workspaces != null && (synced || cachedAtMs != null || workspaces.items.isNotEmpty())
}

/** A needs-you card's choice on its way to the host, or why it failed. */
internal data class CardWork(val busy: Boolean = false, val error: String? = null)

internal data class DevicesState(
    val devices: List<DeviceProjection> = emptyList(),
    val networkAvailable: Boolean = true,
    val loaded: Boolean = false,
    /** The selected host (HostsModel's active entry); its outages get the full status line. */
    val active: String? = null,
)

internal enum class DeviceStatus { Online, Updating, Loading, Reconnecting, Offline, NeedsAttention }

private val UNPAIRED = setOf("unpaired", "signed_out", "signing_out")

/** A device the list merges: paired, or still loading its pairing state. */
internal fun isPairedDevice(row: HostRow): Boolean = row.view == null || row.view.auth_state !in UNPAIRED

/** Follows the connection UI rules: nothing until the core's notice, then a slim line; offline keeps cached rows. */
internal fun deviceStatus(device: DeviceProjection, networkAvailable: Boolean): DeviceStatus {
    val view = device.view
    return when {
        view != null && (view.auth_state == "repair_required" || view.trust_proposal != null || view.update_required) -> DeviceStatus.NeedsAttention
        device.row?.fatal == true || !networkAvailable -> DeviceStatus.Offline
        view != null && view.connection_notice && view.connection in setOf("failed", "reconnecting", "offline") -> DeviceStatus.Offline
        view != null && view.phase == "failed" && view.error != null -> DeviceStatus.Offline
        !device.hasData -> DeviceStatus.Loading
        !device.synced -> DeviceStatus.Updating
        view != null && view.connection_notice && view.connection != "ready" -> DeviceStatus.Reconnecting
        else -> DeviceStatus.Online
    }
}

/**
 * The device the list is about: the active host, the device or workspace the list is filtered to,
 * or the only one shown. Its outages get the full status line with Retry.
 */
internal fun isProminentDevice(hostId: String, active: String?, filter: ListFilter, visibleCount: Int): Boolean =
    visibleCount <= 1 || hostId == active || hostId == filter.device || hostId == filter.wsHost

/**
 * Whether a device gets its own line over the list. Another device's outage (often a stale
 * pairing nobody uses) stays out of the way: its rows dim, the device chip carries a quiet badge
 * and Devices… names it. Loading and needs-attention lines show for every device.
 */
internal fun showsDeviceLine(status: DeviceStatus, prominent: Boolean): Boolean = when (status) {
    DeviceStatus.Online -> false
    DeviceStatus.Offline, DeviceStatus.Reconnecting -> prominent
    DeviceStatus.Updating, DeviceStatus.Loading, DeviceStatus.NeedsAttention -> true
}

/** Offline devices whose line is suppressed, for the device chip's badge. */
internal fun quietOfflineDevices(state: DevicesState, filter: ListFilter): List<DeviceProjection> {
    val visible = visibleDevices(state.devices, filter)
    return visible.filter { d ->
        deviceStatus(d, state.networkAvailable) == DeviceStatus.Offline &&
            !isProminentDevice(d.hostId, state.active, filter, visible.size)
    }
}

/**
 * Whether a device's open questions belong in Needs you: every paired host that can still answer
 * them, whichever one is selected. Questions from an unreachable or revoked host can't be sent, so
 * they wait until it is back instead of competing with a live host's copy.
 */
internal fun deliversQuestions(device: DeviceProjection, networkAvailable: Boolean): Boolean =
    (device.row?.let(::isPairedDevice) ?: true) && deviceStatus(device, networkAvailable) !in
        setOf(DeviceStatus.Offline, DeviceStatus.NeedsAttention)

/** Needs-you questions across every connected device, each kept with the device that owns it. */
internal fun deliveredQuestions(devices: List<DeviceProjection>, networkAvailable: Boolean): List<Pair<DeviceProjection, ChatQuestionCard>> =
    devices.filter { deliversQuestions(it, networkAvailable) }.flatMap { d -> d.questions.distinctBy { it.id }.map { d to it } }

/** The device menu's status words ("online", "slow · loading", "offline · showing cached"). */
internal fun deviceStatusLabel(status: DeviceStatus, hasData: Boolean): String = when (status) {
    DeviceStatus.Online -> "online"
    DeviceStatus.Updating, DeviceStatus.Loading -> "loading"
    DeviceStatus.Reconnecting -> "reconnecting"
    DeviceStatus.Offline -> if (hasData) "offline · showing cached" else "offline"
    DeviceStatus.NeedsAttention -> "needs attention"
}

/** Owns no host state: it only reads each saved host's core and warm cache through their public APIs. */
internal class AllDevicesModel(
    private val hosts: HostsModel,
    private val cache: ViewCache? = null,
    signals: AppSignals? = null,
) : ViewModel() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutableState = MutableStateFlow(DevicesState())
    val state = mutableState.asStateFlow()
    private val jobs = mutableMapOf<String, Job>()
    private val followedVersions = mutableMapOf<String, Int>()

    init {
        scope.launch {
            combine(hosts.state, hosts.sessionVersions) { value, versions -> value to versions }.collect { (value, versions) ->
                if (value.loading) return@collect
                val ids = value.rows.map { it.saved.id }.toSet()
                (jobs.keys - ids).forEach { jobs.remove(it)?.cancel(); followedVersions.remove(it) }
                mutableState.update { current ->
                    current.copy(loaded = true, active = value.active, devices = value.rows.map { row ->
                        val known = current.devices.find { it.hostId == row.saved.id }
                        // A sign-out, removal, or revocation retires that device's rows and companions at once.
                        if (known == null || row.view?.auth_state in HostsModel.WIPED) DeviceProjection(row.saved.id, row.saved.label, row)
                        else if (row.view?.auth_state == "repair_required" || row.view?.trust_proposal != null) known.copy(label = row.saved.label, row = row).withoutAccess()
                        else known.copy(label = row.saved.label, row = row)
                    })
                }
                ids.forEach { id ->
                    val ver = versions[id] ?: 0
                    if (id !in jobs || followedVersions[id] != ver) {
                        jobs.remove(id)?.cancel()
                        followedVersions[id] = ver
                        jobs[id] = scope.launch { follow(id) }
                    }
                }
            }
        }
        signals?.let { source ->
            scope.launch { source.network.collect { n -> mutableState.update { it.copy(networkAvailable = n.available) } } }
        }
    }

    private fun update(id: String, change: (DeviceProjection) -> DeviceProjection) {
        mutableState.update { s -> s.copy(devices = s.devices.map { if (it.hostId == id) change(it) else it }) }
    }

    private fun wiped(id: String) = state.value.devices.find { it.hostId == id }?.view?.auth_state in HostsModel.WIPED

    private suspend fun follow(id: String) = coroutineScope {
        // The warm cache shows at once; it never replaces a projection this session has synced.
        cache?.let { store ->
            launch {
                val saved = store.load(id) ?: return@launch
                update(id) {
                    if (it.synced || it.hasData || wiped(id)) it
                    else it.copy(workspaces = saved.workspaces, attention = null, cachedAtMs = saved.saved_at_ms)
                }
            }
        }
        val core = try { hosts.core(id) } catch (e: CancellationException) { throw e } catch (_: Exception) { null } ?: return@coroutineScope
        if (core.shared.value.attention == null || core.shared.value.workspaces == null) {
            launch { try { core.refreshShared() } catch (e: CancellationException) { throw e } catch (_: Exception) { } }
        }
        hosts.pairing(id)?.questions?.let { inbox ->
            launch {
                inbox.forms.map { forms -> forms.map { it.card } }.distinctUntilChanged().collect { cards ->
                    update(id) { it.copy(questions = cards, inbox = inbox) }
                }
            }
            // With the cards it speaks for: "loaded" must never arrive before the list, or old questions would read as new.
            launch { inbox.feed.collect { feed -> update(id) {
                if (isCompanionHostRevoked(it)) it else it.copy(questions = inbox.forms.value.map { form -> form.card }, questionFeed = feed)
            } } }
        }
        // Observe this host's companion projection and trigger companion_refresh on ready/reconnect.
        launch {
            try {
                applyCompanion(id, core.query("companion"))
            } catch (e: CancellationException) { throw e } catch (_: Exception) { }
            core.views.map { it["companion"] }.distinctUntilChanged().collect { elem ->
                if (elem != null) applyCompanion(id, elem)
            }
        }
        // Observe this host's companion_crew_index so sidebar/switcher avatar rings stay live via change journal.
        launch {
            try {
                applyCrewIndex(id, core.query("companion_crew_index"))
            } catch (e: CancellationException) { throw e } catch (_: Exception) { }
            core.views.map { it["companion_crew_index"] }.distinctUntilChanged().collect { elem ->
                if (elem != null) applyCrewIndex(id, elem)
            }
        }
        // Needs you counts every computer, not only the selected one: read each when it is ready in the
        // foreground. The core re-reads the panel itself on `companions` changes.
        launch {
            try { applyNeeds(id, core.query("companion_needs_you")) } catch (e: CancellationException) { throw e } catch (_: Exception) { }
            core.views.map { it["companion_needs_you"] }.distinctUntilChanged().collect { elem -> if (elem != null) applyNeeds(id, elem) }
        }
        launch {
            core.hosts.map { q -> q?.data?.items?.firstOrNull().let { it != null && it.phase == "ready" && it.auth_state == "paired" && it.trust_proposal == null &&
                it.lifecycle == Lifecycle.foreground } }.distinctUntilChanged().collect { ready -> if (ready) refreshNeeds(id, core) }
        }
        launch {
            var wasReady = false
            core.hosts.map { it?.data?.items?.firstOrNull() }.collect { view ->
                val revoked = view != null && (view.auth_state in REVOKED_COMPANION_AUTH || view.trust_proposal != null)
                if (revoked) {
                    wasReady = false
                    update(id) { it.withoutAccess() }
                    CompanionThreads.update(id, emptyList())
                    return@collect
                }
                val isReady = view != null && view.phase == "ready" && view.auth_state == "paired"
                val proj = state.value.devices.find { it.hostId == id }
                val cur = proj?.companions
                if (isReady && (!wasReady || cur == null || (!cur.loaded && !cur.loading && cur.supported))) {
                    wasReady = true
                    if (cur?.loading != true && cur?.supported != false) {
                        try {
                            val intentId = UUID.randomUUID().toString()
                            core.send { n, w -> EventCompanionRefresh(now_ms = n, wall_time_ms = w, intent_id = intentId) }
                        } catch (e: CancellationException) { throw e } catch (_: Exception) { }
                    }
                    val curIndex = proj?.crewIndex
                    if (cur?.supported != false && curIndex?.loaded != true && curIndex?.loading != true) {
                        try {
                            val intentId = UUID.randomUUID().toString()
                            core.send { n, w -> EventCompanionCrewIndexRefresh(now_ms = n, wall_time_ms = w, intent_id = intentId) }
                        } catch (e: CancellationException) { throw e } catch (_: Exception) { }
                    }
                } else if (!isReady) {
                    wasReady = false
                }
            }
        }
        // Every snapshot applies to this device's rows only, so a late reply can't touch another device.
        core.shared.collect { snap -> apply(id, snap) }
    }

    private fun applyCompanion(id: String, elem: kotlinx.serialization.json.JsonElement) {
        val view = try { CoreJson.decodeFromJsonElement<CompanionQuery>(elem).data } catch (_: Exception) { null } ?: return
        val currentDevice = state.value.devices.find { it.hostId == id }
        if (currentDevice != null && isCompanionHostRevoked(currentDevice)) {
            update(id) { it.withoutAccess() }
            CompanionThreads.update(id, emptyList())
            return
        }
        update(id) { prev ->
            // Keep the last loaded companion list across transient background refreshes so the
            // sidebar avatar never flashes empty/yellow while a host re-reads its roster.
            val merged = if (!view.loaded && view.supported && prev.companions?.loaded == true) {
                prev.companions.copy(loading = view.loading)
            } else view
            prev.copy(companions = merged)
        }
        if (view.loaded) CompanionThreads.update(id, view.companions)
    }

    private suspend fun refreshNeeds(id: String, core: CoreHost) {
        if (state.value.devices.find { it.hostId == id }?.companions?.supported == false) return
        try { core.send { n, w -> EventCompanionNeedsYouRefresh(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString()) } }
        catch (e: CancellationException) { throw e } catch (_: Exception) { }
    }

    private fun applyNeeds(id: String, elem: kotlinx.serialization.json.JsonElement) {
        val view = try { CoreJson.decodeFromJsonElement<CompanionNeedsYouQuery>(elem).data } catch (_: Exception) { null } ?: return
        update(id) { if (isCompanionHostRevoked(it)) it.copy(needs = null) else it.copy(needs = view) }
    }

    // ---- The new-question cue: here, so a fold or a rotation never announces a question twice ----

    private var cueState = CueState()
    private val mutableCue = MutableStateFlow<List<NeedsYouItem.Question>>(emptyList())
    val cue = mutableCue.asStateFlow()
    fun clearCue() { mutableCue.value = emptyList() }

    /** What isn't [allowed], or is [onScreen] already, still counts as announced. */
    fun observeCue(devices: DevicesState, allowed: Boolean, onScreen: (NeedsYouItem.Question) -> Boolean) {
        val (next, fresh) = freshQuestionCue(cueState, devices)
        cueState = next
        val open = needsYouItems(devices).filterIsInstance<NeedsYouItem.Question>().mapTo(mutableSetOf()) { it.key }
        // One that was opened or answered is done with: it doesn't come back when its screen closes.
        mutableCue.update { old -> if (allowed) pendingCue((old + fresh).distinctBy { it.key }, open, onScreen) else emptyList() }
    }

    // ---- Needs-you cards, answered on the computer they came from without switching to it ----

    private val mutableCardWork = MutableStateFlow<Map<String, CardWork>>(emptyMap())
    val cardWork = mutableCardWork.asStateFlow()

    fun resolveCard(item: NeedsYouItem.Card, choice: CardChoice) {
        val key = item.key
        if (mutableCardWork.value[key]?.busy == true) return
        mutableCardWork.update { it + (key to CardWork(busy = true)) }
        val card = item.card
        val owner = item.entry.id
        val hostId = item.device.hostId
        scope.launch {
            var error: String? = "Couldn't reach the host. Try again."
            try {
                val core = hosts.core(hostId) ?: return@launch // the finally below reports it
                val id = UUID.randomUUID().toString()
                core.send { n, w -> when (choice) {
                    is CardChoice.Routine -> EventCompanionRoutineResolve(now_ms = n, wall_time_ms = w, intent_id = id, id = owner, schedule_id = card.schedule_id, approve = choice.approve)
                    is CardChoice.Access -> EventCompanionAccessResolve(now_ms = n, wall_time_ms = w, intent_id = id, id = owner, request_id = card.request_id, action = choice.action)
                    is CardChoice.SelfChange -> EventCompanionSelfChangeResolve(now_ms = n, wall_time_ms = w, intent_id = id, id = owner, request_id = card.request_id, approve = choice.approve)
                    is CardChoice.Decision -> EventCompanionDecisionUpdate(now_ms = n, wall_time_ms = w, intent_id = id, id = owner,
                        decision_id = card.decision_id.ifEmpty { card.id }, action = choice.action, snooze_ms = choice.snoozeMs)
                } }
                val op = withTimeoutOrNull(CompanionSession.SAVE_TIMEOUT_MS) { awaitOperation(core, id) }
                error = when {
                    op == null -> "The host didn't answer. Try again."
                    op.state == "succeeded" -> null
                    else -> companionError(op.error)
                }
                if (error == null) {
                    update(hostId) { prev ->
                        val needs = prev.needs ?: return@update prev
                        val remaining = needs.cards.filterNot { it == card }
                        if (remaining.size == needs.cards.size) prev else prev.copy(needs = needs.copy(cards = remaining))
                    }
                }
                refreshNeeds(hostId, core)
            } catch (e: CancellationException) { throw e } catch (_: Exception) {
            } finally {
                mutableCardWork.update { if (error == null) it - key else it + (key to CardWork(error = error)) }
            }
        }
    }

    private fun applyCrewIndex(id: String, elem: kotlinx.serialization.json.JsonElement) {
        val view = try { CoreJson.decodeFromJsonElement<CompanionCrewIndexQuery>(elem).data } catch (_: Exception) { null } ?: return
        val currentDevice = state.value.devices.find { it.hostId == id }
        if (currentDevice != null && isCompanionHostRevoked(currentDevice)) {
            update(id) { it.copy(crewIndex = null) }
            return
        }
        update(id) { it.copy(crewIndex = view) }
    }

    private fun apply(id: String, snap: CoreHost.SharedSnapshot) {
        val view = snap.hosts?.data?.items?.firstOrNull()
        val workspaces = snap.workspaces?.data
        val attention = snap.attention?.data
        if (view?.auth_state in HostsModel.WIPED) {
            update(id) { it.withoutAccess().copy(workspaces = null, attention = null, cachedAtMs = null, synced = false) }
            CompanionThreads.update(id, emptyList())
            return
        }
        if (view?.auth_state == "repair_required" || view?.trust_proposal != null) {
            update(id) { it.withoutAccess() }
            CompanionThreads.update(id, emptyList())
        }
        update(id) { p ->
            val synced = p.synced || view?.sync_state == "ready"
            when {
                // A background refresh never swaps the last complete projection for a loading one.
                p.synced && view?.sync_state == "loading" && p.workspaces != null -> p
                synced && workspaces != null -> p.copy(workspaces = workspaces, attention = attention ?: p.attention, cachedAtMs = null, synced = true)
                p.cachedAtMs != null -> p
                workspaces != null && (view?.sync_state in setOf("ready", "stale") || workspaces.items.isNotEmpty()) ->
                    p.copy(workspaces = workspaces, attention = attention)
                else -> p
            }
        }
    }

    /** Retry for one device: skips its backoff and re-reads its snapshot and needs list; other devices are untouched. */
    fun retry(id: String) {
        hosts.retry(id)
        val ready = state.value.devices.find { it.hostId == id }?.view?.let { it.phase == "ready" && it.auth_state == "paired" } == true
        val core = hosts.currentCoreOrNull(id)
        if (ready && core != null) scope.launch { refreshNeeds(id, core) }
    }

    override fun onCleared() { scope.cancel() }
}

// ---- Filter ----

/** Device and workspace filters. The workspace is always {host, workspace_id}, never a name. */
internal data class ListFilter(val device: String? = null, val wsHost: String? = null, val wsId: String? = null) {
    val scoped get() = wsHost != null && wsId != null
}

internal val ListFilterSaver = Saver<ListFilter, List<String>>(
    save = { arrayListOf(it.device.orEmpty(), it.wsHost.orEmpty(), it.wsId.orEmpty()) },
    restore = { ListFilter(it[0].ifEmpty { null }, it[1].ifEmpty { null }, it[2].ifEmpty { null }) },
)

/** The last filter, kept across restarts. Ids only (no titles or paths). */
internal object ListFilterPrefs {
    private const val FILE = "verde-chat-list"
    fun load(context: Context): ListFilter = context.getSharedPreferences(FILE, Context.MODE_PRIVATE).let {
        ListFilter(it.getString("device", null), it.getString("ws_host", null), it.getString("ws_id", null))
    }
    fun save(context: Context, filter: ListFilter) {
        context.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit()
            .putString("device", filter.device).putString("ws_host", filter.wsHost).putString("ws_id", filter.wsId).apply()
    }
}

/**
 * The filter as it applies now: a removed or unpaired device resets to All, one paired device needs no
 * device filter, and a workspace its device no longer has (once that device has data) resets to All.
 */
internal fun effectiveFilter(filter: ListFilter, devices: List<DeviceProjection>): ListFilter {
    val paired = devices.filter { d -> d.row?.let(::isPairedDevice) ?: true }
    val ids = paired.map { it.hostId }.toSet()
    val device = filter.device?.takeIf { it in ids && paired.size > 1 }
    var wsHost = filter.wsHost?.takeIf { it in ids && (device == null || it == device) }
    var wsId = filter.wsId.takeIf { wsHost != null }
    val owner = paired.find { it.hostId == wsHost }
    if (owner != null && owner.hasData && owner.workspaces?.items?.none { it.workspace_id == wsId } == true) { wsHost = null; wsId = null }
    if (wsHost == null || wsId == null) { wsHost = null; wsId = null }
    return ListFilter(device, wsHost, wsId)
}

// ---- Rows ----

internal fun HostView?.supportsPinning() = "chat.pin.v1" in this?.capabilities.orEmpty()
internal fun HostView?.supportsReviews() = "chat.review.v1" in this?.capabilities.orEmpty()

internal fun isLegacyHumanInitiated(workspaceId: String, threadId: String): Boolean {
    if (workspaceId == COMPANIONS_WORKSPACE_ID) return false
    return !threadId.startsWith("cli-thread-") &&
        !threadId.startsWith("remote-thread-") &&
        !threadId.startsWith("schedule-thread-") &&
        !threadId.startsWith("daemon-thread-") &&
        !threadId.startsWith("companion-thread-") &&
        !threadId.startsWith("subagent:")
}

internal data class ListRow(
    val hostId: String,
    val device: String,
    val workspaceId: String,
    val threadId: String,
    val title: String,
    val provider: String?,
    val status: String,
    val state: ChatState,
    val lastActivityMs: Long?,
    val workspaceLabel: String,
    val orchestration: String = "",
    /** The device is offline: its cached row is shown dimmed. */
    val stale: Boolean = false,
    val pinned: Boolean = false,
    val pinnedAtMs: Long? = null,
    val canPin: Boolean = false,
    val reviewedAtMs: Long? = null,
    val reviewedBy: String? = null,
    val canReview: Boolean = false,
    /** True when a human initiated this chat; only human-initiated chats enter To review. */
    val humanInitiated: Boolean = true,
    /** The core's "Orchestrating: 2 chats working" while a linked chat works; empty shows no icon. */
    val orchestrating: String = "",
) {
    val key get() = "$hostId/$workspaceId/$threadId"
}

internal data class ListSections(
    val needs: List<ListRow> = emptyList(),
    val pinned: List<ListRow> = emptyList(),
    val running: List<ListRow> = emptyList(),
    /** Settled chats, including those still awaiting review. */
    val recent: List<ListRow> = emptyList(),
    val archived: Int = 0,
) {
    val all get() = needs + pinned + running + recent
}

private val byRecency = compareByDescending<ListRow> { it.lastActivityMs ?: Long.MIN_VALUE }
    .thenBy { it.device }.thenBy { it.workspaceId }.thenBy { it.threadId }

private val byPinOrder = compareBy<ListRow> { it.pinnedAtMs ?: Long.MAX_VALUE }
    .then(byRecency)

/** One device's sections from its own projection: the core's attention lists, or its thread states as a fallback. */
internal fun deviceSections(device: DeviceProjection, wsId: String?, hidden: Set<String>, stale: Boolean,
    hiddenByHost: Set<String> = emptySet()): ListSections {
    val items = device.workspaces?.items.orEmpty()
    val labels = workspaceLabels(items)
    val threads = items.flatMap { it.threads }.associateBy { it.workspace_id to it.thread_id }
    val openIds = items.filter { it.open }.map { it.workspace_id }.toSet()
    val deviceHidden = if (hiddenByHost.isEmpty()) hidden else hidden + hiddenByHost.mapNotNull { key ->
        val sep = key.indexOf('\u001f')
        if (sep > 0 && key.substring(0, sep) == device.hostId) key.substring(sep + 1) else null
    }
    val canPin = device.row?.view.supportsPinning()
    val canReview = device.row?.view.supportsReviews()
    fun row(ws: String, id: String, title: String, status: String, at: Long?, state: ChatState, humanInitiated: Boolean? = null): ListRow {
        val known = threads[ws to id]
        val resolvedHuman = known?.human_initiated ?: humanInitiated ?: isLegacyHumanInitiated(ws, id)
        return ListRow(device.hostId, device.label, ws, id, title.ifBlank { known?.title.orEmpty() }, known?.provider,
            status.ifEmpty { known?.status.orEmpty() }, state, at ?: known?.last_activity_at_ms,
            labels[ws] ?: items.find { it.workspace_id == ws }?.label ?: ws, known?.orchestration_subtitle.orEmpty(), stale,
            pinned = known?.pinned == true, pinnedAtMs = known?.pinned_at_ms, canPin = canPin,
            reviewedAtMs = known?.reviewed_at_ms, reviewedBy = known?.reviewed_by, canReview = canReview,
            humanInitiated = resolvedHuman,
            orchestrating = known?.orchestrating_label.orEmpty())
    }
    fun inScope(ws: String, thread: String) = (wsId == null || ws == wsId) && ws != COMPANIONS_WORKSPACE_ID && thread !in deviceHidden
    val seen = HashSet<Pair<String, String>>()
    fun List<ListRow>.once() = filter { seen.add(it.workspaceId to it.threadId) }
    val attention = device.attention
    val attentionState = HashMap<Pair<String, String>, Pair<ChatState, String>>()
    if (attention != null) {
        attention.recent.forEach { attentionState[it.workspace_id to it.thread_id] = chatState(it.state) to it.status }
        attention.unread_chats.forEach { attentionState[it.workspace_id to it.thread_id] = ChatState.Unread to it.status }
        attention.running.forEach { attentionState[it.workspace_id to it.thread_id] = ChatState.Running to it.status }
        attention.failed.forEach { attentionState[it.workspace_id to it.thread_id] = ChatState.Failed to it.status }
        attention.needs.forEach { attentionState[it.workspace_id to it.thread_id] = ChatState.NeedsYou to (threads[it.workspace_id to it.thread_id]?.status.orEmpty()) }
    }
    val pinned = items.filter { (wsId != null && it.workspace_id == wsId) || (wsId == null && it.open) }
        .flatMap { it.threads }
        .filter { it.pinned && !it.archived && listed(it) && inScope(it.workspace_id, it.thread_id) }
        .map { t ->
            val live = attentionState[t.workspace_id to t.thread_id]
            val st = live?.first ?: if (t.state == null && activeTurn(t.status)) ChatState.Running else chatState(t.state)
            val status = live?.second?.ifEmpty { t.status } ?: t.status
            row(t.workspace_id, t.thread_id, t.title, status, t.last_activity_at_ms, st)
        }.once()
    val needs: List<ListRow>
    val running: List<ListRow>
    if (attention != null) {
        needs = (attention.needs.filter { inScope(it.workspace_id, it.thread_id) }.map { n ->
            val known = threads[n.workspace_id to n.thread_id]
            row(n.workspace_id, n.thread_id, n.title, known?.status.orEmpty(), known?.last_activity_at_ms, ChatState.NeedsYou)
        } + attention.failed.filter { inScope(it.workspace_id, it.thread_id) }.map {
            row(it.workspace_id, it.thread_id, it.title, it.status, it.last_activity_at_ms, ChatState.Failed, it.human_initiated)
        }).once()
        running = attention.running.filter { inScope(it.workspace_id, it.thread_id) }
            .map { row(it.workspace_id, it.thread_id, it.title, it.status, it.last_activity_at_ms, ChatState.Running, it.human_initiated) }.once()
    } else {
        val live = items.filter { (wsId != null && it.workspace_id == wsId) || (wsId == null && it.open) }
            .flatMap { it.threads }.filter { !it.archived && listed(it) && inScope(it.workspace_id, it.thread_id) }
        // Older cached summaries omit state. Keep their live work out of Done.
        fun projected(t: ThreadSummary) = if (t.state == null && activeTurn(t.status)) ChatState.Running else chatState(t.state)
        needs = live.filter { projected(it) in setOf(ChatState.NeedsYou, ChatState.Failed) }
            .map { row(it.workspace_id, it.thread_id, it.title, it.status, it.last_activity_at_ms, chatState(it.state)) }.once()
        running = live.filter { projected(it) == ChatState.Running }
            .map { row(it.workspace_id, it.thread_id, it.title, it.status, it.last_activity_at_ms, ChatState.Running) }.once()
    }
    if (wsId != null) {
        val ws = items.find { it.workspace_id == wsId }
        val all = ws?.let(::workspaceThreads).orEmpty().filter { listed(it) && it.thread_id !in deviceHidden }
        val (archived, current) = all.partition { it.archived }
        val chats = current.map { row(it.workspace_id, it.thread_id, it.title, it.status, it.last_activity_at_ms, chatState(it.state)) }.once()
        return ListSections(needs, pinned, running, chats, archived.size)
    }
    // Recent is capped in the core. Keep the full unread projection and use the catalog to
    // retain viewed results even when a burst of completions pushes them out of Recent.
    val attentionRows = (attention?.unread_chats.orEmpty() + attention?.recent.orEmpty())
        .filter { inScope(it.workspace_id, it.thread_id) && (it.workspace_id in openIds || threads[it.workspace_id to it.thread_id] == null) }
        .map { row(it.workspace_id, it.thread_id, it.title, it.status, it.last_activity_at_ms, chatState(it.state), it.human_initiated) }
    val catalog = items.filter { it.open && it.workspace_id != COMPANIONS_WORKSPACE_ID }.flatMap { it.threads }
        .filter { !it.archived && listed(it) && it.thread_id !in deviceHidden }
        .map { row(it.workspace_id, it.thread_id, it.title, it.status, it.last_activity_at_ms, chatState(it.state)) }
    return ListSections(needs, pinned, running, (attentionRows + catalog).once())
}

/** Every visible device's sections, merged by recency. Same-named workspaces stay separate rows. */
internal fun mergedSections(state: DevicesState, filter: ListFilter, hidden: Set<String>, query: String = "",
    hiddenByHost: Set<String> = emptySet()): ListSections {
    val visible = visibleDevices(state.devices, filter)
    val parts = visible.filter { it.hasData }.map { d ->
        val stale = deviceStatus(d, state.networkAvailable) == DeviceStatus.Offline
        deviceSections(d, filter.wsId.takeIf { filter.wsHost == d.hostId }, hidden, stale, hiddenByHost = hiddenByHost)
    }
    val q = query.trim()
    fun List<ListRow>.matching() = if (q.isEmpty()) this else filter {
        it.title.contains(q, ignoreCase = true) || it.workspaceLabel.contains(q, ignoreCase = true) || it.device.contains(q, ignoreCase = true)
    }
    return ListSections(
        parts.flatMap { it.needs }.sortedWith(byRecency).matching(),
        parts.flatMap { it.pinned }.sortedWith(byPinOrder).matching(),
        parts.flatMap { it.running }.sortedWith(byRecency).matching(),
        parts.flatMap { it.recent }.sortedWith(byRecency).matching(),
        parts.sumOf { it.archived },
    )
}

internal fun pairedDevices(devices: List<DeviceProjection>): List<DeviceProjection> = devices.filter { d -> d.row?.let(::isPairedDevice) ?: true }

/** The devices whose rows show: the chosen workspace's device, else the device filter, else every paired one. */
internal fun visibleDevices(devices: List<DeviceProjection>, filter: ListFilter): List<DeviceProjection> {
    val paired = pairedDevices(devices)
    return when {
        filter.wsHost != null -> paired.filter { it.hostId == filter.wsHost }
        filter.device != null -> paired.filter { it.hostId == filter.device }
        else -> paired
    }
}

/** A device's open (or closed) workspaces for the workspace menu, newest first, with their needs-you counts. */
internal fun menuWorkspaces(device: DeviceProjection, open: Boolean): List<Pair<Workspace, Int>> {
    val needs = device.attention?.needs?.groupingBy { it.workspace_id }?.eachCount()
    val questions = device.questions.groupingBy { it.workspace_id }.eachCount()
    return switcherWorkspaces(device.workspaces?.items.orEmpty()).filter { it.open == open }.map { ws ->
        val approvals = needs?.get(ws.workspace_id) ?: if (needs != null) 0
            else ws.threads.count { !it.archived && chatState(it.state) == ChatState.NeedsYou }
        ws to (approvals + (questions[ws.workspace_id] ?: 0))
    }
}

/** "verde" or, when several devices show, "verde · SLS". */
internal fun workspaceFilterLabel(state: DevicesState, filter: ListFilter): String? {
    val device = state.devices.find { it.hostId == filter.wsHost } ?: return null
    val ws = filter.wsId ?: return null
    val name = workspaceLabels(device.workspaces?.items.orEmpty())[ws] ?: ws
    return if (pairedDevices(state.devices).size > 1 && filter.device == null) "$name · ${device.label}" else name
}

/** A stable colour per device (catalog order), from the workspace identity palette. */
internal fun deviceColor(index: Int, accent: Color, dark: Boolean): Color = workspaceColor(index * 3 + 1, accent, dark)
