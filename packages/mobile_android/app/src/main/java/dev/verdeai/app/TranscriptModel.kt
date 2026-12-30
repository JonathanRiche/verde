package dev.verdeai.app

import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.put
import java.util.UUID

/** Encodes the core's revision-1 thread identity exactly like `chat.selectorFor`. */
internal fun chatSelector(prefix: String, workspaceId: String, threadId: String): String =
    encodedSelector(prefix, listOf(workspaceId, threadId))

/** Encodes a `subagent:` selector `[workspaceId, threadId, ...refs]`. */
internal fun subagentSelector(workspaceId: String, threadId: String, refs: List<String>): String =
    encodedSelector("subagent", buildList { add(workspaceId); add(threadId); addAll(refs) })

private fun encodedSelector(prefix: String, parts: List<String>): String {
    val json = JsonArray(parts.map(::JsonPrimitive)).toString()
    val out = StringBuilder(prefix).append(':')
    for (byte in json.encodeToByteArray()) {
        val b = byte.toInt() and 0xFF
        val c = b.toChar()
        if ((c in 'a'..'z') || (c in 'A'..'Z') || (c in '0'..'9') || c == '-' || c == '_' || c == '.' || c == '~') out.append(c)
        else out.append('%').append(HEX[b shr 4]).append(HEX[b and 15])
    }
    return out.toString()
}
private const val HEX = "0123456789ABCDEF"

/** Each collector owns its cache. The core host preserves saved JsonElement identities when a
 * live suffix matches its digest; decode only replaced rows, including edits/reactions/reconnects.
 */
internal class ThreadViewDecoder {
    private var sourceRows: List<JsonElement> = emptyList()
    private var decodedRows: List<ChatRow> = emptyList()

    fun decode(value: JsonElement?): ChatThreadView? = try {
        val envelope = value as? JsonObject
        val data = envelope?.get("data") as? JsonObject
        val rows = data?.get("rows") as? JsonArray
        if (envelope == null || data == null || rows == null) {
            sourceRows = emptyList(); decodedRows = emptyList()
            null
        } else {
            val metadata = JsonObject(envelope + ("data" to JsonObject(data + ("rows" to JsonArray(emptyList())))))
            val view = CoreJson.decodeFromJsonElement<ThreadQuery>(metadata).data
            val decoded = rows.mapIndexed { i, row ->
                if (i < sourceRows.size && row === sourceRows[i]) decodedRows[i]
                else CoreJson.decodeFromJsonElement<ChatRow>(row)
            }
            sourceRows = rows; decodedRows = decoded
            view?.copy(rows = decoded)
        }
    } catch (_: Exception) {
        sourceRows = emptyList(); decodedRows = emptyList()
        null
    }
}

private fun decodeComposer(value: JsonElement?): ChatComposerView? = value?.let {
    try { CoreJson.decodeFromJsonElement<ComposerQuery>(it).data } catch (_: Exception) { null }
}

/**
 * A chat's `thread:` / `composer:` projections as the core re-announces them, decoded off the
 * core thread and conflated: a slow decode skips to the newest view rather than queueing. Live
 * reply text reaches the screen through here once per applied tail page.
 */
internal fun threadViews(
    views: Flow<Map<String, JsonElement>>,
    threadSelector: String,
    composerSelector: String,
    initialThreadRaw: JsonElement? = null,
    initialThreadDecoded: ChatThreadView? = null,
    initialComposerRaw: JsonElement? = null,
    initialComposerDecoded: ChatComposerView? = null,
): Flow<Pair<ChatThreadView?, ChatComposerView?>> = flow {
    val decoder = ThreadViewDecoder()
    var seededThreadRaw = initialThreadRaw
    var seededThreadDecoded = initialThreadDecoded
    var seededComposerRaw = initialComposerRaw
    var seededComposerDecoded = initialComposerDecoded
    views.map { it[threadSelector] to it[composerSelector] }.distinctUntilChanged()
        .collect { (thread, composer) ->
            val decodedThread = if (thread != null && thread === seededThreadRaw) {
                seededThreadDecoded
            } else {
                seededThreadRaw = null
                seededThreadDecoded = null
                decoder.decode(thread)
            }
            val decodedComposer = if (composer != null && composer === seededComposerRaw) {
                seededComposerDecoded
            } else {
                seededComposerRaw = null
                seededComposerDecoded = null
                decodeComposer(composer)
            }
            emit(decodedThread to decodedComposer)
        }
}.flowOn(Dispatchers.Default).conflate()

/**
 * Which on-screen surface currently owns the core's single `focus` slot. A screen only clears
 * focus it still owns, so a late unfocus from a screen being left never clobbers the next one.
 * Other focus-sending screens (e.g. the terminal view) should claim it the same way.
 */
internal object FocusClaim {
    var owner: Any? = null
}

internal data class TranscriptState(
    val workspaceId: String,
    val threadId: String,
    val browse: BrowseState = BrowseState(),
    val thread: ChatThreadView? = null,
    val composer: ChatComposerView? = null,
    /** Error code of the latest failed `focus` receipt, e.g. `unavailable` or `thread_unavailable`. */
    val focusError: String? = null,
    val stopSending: Boolean = false,
    val fatal: Boolean = false,
    /** Failed (never delivered) messages the user removed from view (S19). */
    val removed: Set<String> = emptySet(),
    val inbox: QuestionInbox? = null,
    val openQuestions: List<ChatQuestionCard> = emptyList(),
    val resolvedQuestions: List<ChatQuestionCard> = emptyList(),
    val recentlyResolvedQuestions: List<ChatQuestionCard> = emptyList(),
) {
    /** A send failed: its message row shows the error, Retry and Remove (S19), not the chat banner. */
    val sendFailed get() = thread?.rows?.any { it.role == "user" && it.delivery == "failed" && it.id !in removed } == true
    val turn get() = thread?.turn?.takeIf { activeTurn(it.status) }
    val canStop get() = composer?.can_stop == true && turn?.stop_pending == false && !stopSending
    val stopping get() = turn?.stop_pending == true || stopSending
}

internal fun activeTurn(status: String) = status in setOf("working", "waiting", "accepted", "running", "waiting_approval")

/**
 * One chat thread of the selected host. The transcript, page, turn and composer all come from the
 * core's `thread:` / `composer:` projections; this class only turns UI actions into intents.
 * Message bodies are never logged or persisted here.
 */
internal class TranscriptModel(
    private val hosts: HostsModel,
    private val browse: StateFlow<BrowseState>,
    val workspaceId: String,
    val threadId: String,
    private val unfocusDelayMs: Long = UNFOCUS_DELAY_MS,
    private val targetHostId: String? = null,
    /** Renders while no host is connected; the app passes the core's stateless query. */
    private val directRender: ((String) -> ByteArray)? = null,
) : ViewModel(), MarkdownSource {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val threadSelector = chatSelector("thread", workspaceId, threadId)
    val composerSelector = chatSelector("composer", workspaceId, threadId)
    private var seededHostId: String? = null
    private var seededThreadRaw: JsonElement? = null
    private var seededComposerRaw: JsonElement? = null
    private val mutableState = MutableStateFlow(initialTranscriptState())
    val state = mutableState.asStateFlow()
    private val visible = MutableStateFlow(false)

    private data class SeededViews(
        val threadRaw: JsonElement?,
        val thread: ChatThreadView?,
        val composerRaw: JsonElement?,
        val composer: ChatComposerView?,
    )

    private fun cachedViewsFor(hostId: String?): SeededViews {
        val views = hostId?.let(hosts::currentCoreOrNull)?.views?.value
            ?: return SeededViews(null, null, null, null)
        val threadRaw = views[threadSelector]
        val composerRaw = views[composerSelector]
        // Reuse the initial synchronous decode when observe() immediately binds the same host
        // with unchanged view references instead of decoding the full transcript twice on Main.
        val current = if (hostId == seededHostId) mutableState.value else null
        val thread = if (current != null && threadRaw != null && threadRaw === seededThreadRaw) current.thread
            else threadRaw?.let { ThreadViewDecoder().decode(it) }
        val composer = if (current != null && composerRaw != null && composerRaw === seededComposerRaw) current.composer
            else decodeComposer(composerRaw)
        return SeededViews(threadRaw, thread, composerRaw, composer)
    }

    private fun initialTranscriptState(): TranscriptState {
        val initialHost = targetHostId ?: browse.value.hostId
        val seeded = cachedViewsFor(initialHost)
        seededHostId = initialHost
        seededThreadRaw = seeded.threadRaw
        seededComposerRaw = seeded.composerRaw
        return TranscriptState(
            workspaceId = workspaceId,
            threadId = threadId,
            browse = scopedBrowse(browse.value, initialHost?.let(hosts::currentCoreOrNull)?.hosts?.value?.data?.items?.firstOrNull()),
            thread = seeded.thread,
            composer = seeded.composer,
        )
    }

    private var core: CoreHost? = null
    private val connected = MutableStateFlow<CoreHost?>(null)
    private var focused = false
    private var focusIntent: String? = null
    private var focusEpoch = -1
    private var readyEpoch = 0
    private var requestedCursor: String? = null
    private val renders = RenderCache()
    /** D-09: this thread's approval decisions (helpers in Approvals.kt are shared with D-14). */
    val approvals = ApprovalController(viewModelScope, workspaceId, threadId, state.map { it.thread }, host = { core })

    private fun activeHostId(): String? = targetHostId ?: browse.value.hostId
    override val mediaOrigin get() = MediaOrigin(activeHostId(), workspaceId)

    private fun scopedBrowse(value: BrowseState, hostView: HostView? = null): BrowseState {
        val target = targetHostId ?: return value
        if (value.hostId == target) return value
        val row = hosts.state.value.rows.find { it.saved.id == target }
        return BrowseState(
            hostId = target,
            row = row?.copy(view = hostView ?: row.view),
            networkAvailable = value.networkAvailable,
            fatal = row?.fatal == true,
        )
    }

    init {
        scope.launch {
            browse.collect { value ->
                mutableState.update { it.copy(browse = scopedBrowse(value, core?.hosts?.value?.data?.items?.firstOrNull())) }
            }
        }
        scope.launch {
            val hostIdFlow = if (targetHostId != null) flowOf(targetHostId) else browse.map { it.hostId }
            combine(hostIdFlow, hosts.sessionVersions) { id, versions ->
                id to (id?.let { versions[it] } ?: 0)
            }.distinctUntilChanged().collectLatest { (id, _) -> observe(id) }
        }
    }

    private suspend fun observe(id: String?) = coroutineScope {
        core = null; connected.value = null; focused = false; focusIntent = null; focusEpoch = -1; readyEpoch = 0; requestedCursor = null
        val seeded = cachedViewsFor(id)
        seededHostId = id
        seededThreadRaw = seeded.threadRaw
        seededComposerRaw = seeded.composerRaw
        mutableState.update {
            it.copy(
                browse = scopedBrowse(browse.value, id?.let(hosts::currentCoreOrNull)?.hosts?.value?.data?.items?.firstOrNull()),
                thread = seeded.thread,
                composer = seeded.composer,
                inbox = null,
                openQuestions = emptyList(),
                resolvedQuestions = emptyList(),
                recentlyResolvedQuestions = emptyList(),
                focusError = null,
                fatal = false,
            )
        }
        if (id == null) return@coroutineScope
        val host = hosts.currentCoreOrNull(id) ?: try { hosts.core(id) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        if (host == null) { mutableState.update { it.copy(fatal=true) }; return@coroutineScope }
        core = host
        connected.value = host
        val inbox = hosts.pairing(id)?.questions
        if (inbox != null) {
            mutableState.update { it.copy(inbox = inbox) }
            launch {
                inbox.forms.map { forms -> forms.map { it.card }.filter { it.belongsTo(workspaceId, threadId) } }
                    .distinctUntilChanged().collect { pending -> mutableState.update { it.copy(openQuestions = pending) } }
            }
            launch {
                inbox.recentlyResolved.map { list -> list.filter { it.belongsTo(workspaceId, threadId) } }
                    .distinctUntilChanged().collect { recent -> mutableState.update { it.copy(recentlyResolvedQuestions = recent) } }
            }
            launch {
                inbox.followThread(host, workspaceId, threadId, visible) { history ->
                    mutableState.update { it.copy(resolvedQuestions = history) }
                }
            }
        }
        launch {
            threadViews(
                host.views,
                threadSelector,
                composerSelector,
                initialThreadRaw = seeded.threadRaw,
                initialThreadDecoded = seeded.thread,
                initialComposerRaw = seeded.composerRaw,
                initialComposerDecoded = seeded.composer,
            )
                .collect { (thread, composer) ->
                    mutableState.update { it.copy(thread=thread, composer=composer) }
                }
        }
        // A2-2: the turn or approval settling here updates Home's panes (and the companion's
        // needs-you badge) now, not on the next sync.
        launch {
            mutableState.map { s -> s.thread?.let { t -> Triple(t.turn?.turn_id, t.turn?.status, t.approval?.call_id to t.approval?.resolution) } }
                .distinctUntilChanged().drop(1).collect { host.refreshShared() }
        }
        launch { host.failed.collect { failed -> if (failed) mutableState.update { it.copy(fatal=true) } } }
        var lastReady = false
        var lastSyncReady = false
        var lastCatalogHasThread = false
        val hasCatalogThread = host.workspaces
            .map { query ->
                query?.data?.items?.any { ws -> ws.workspace_id == workspaceId && ws.threads.any { it.thread_id == threadId } } == true
            }
            .distinctUntilChanged()
        combine(
            visible,
            host.hosts,
            host.operations,
            browse.map { it.networkAvailable },
            hasCatalogThread,
        ) { shown, query, operations, network, catalogHasThread ->
            val view = query?.data?.items?.firstOrNull()
            if (targetHostId != null && browse.value.hostId != targetHostId) {
                mutableState.update { it.copy(browse = scopedBrowse(browse.value, view)) }
            }
            Gate(shown, ready(view), view?.sync_state == "ready", settling(view, network), failure(operations), catalogHasThread)
        }
            .distinctUntilChanged()
            .collectLatest { gate ->
                if ((gate.ready && !lastReady) || (gate.syncReady && !lastSyncReady) || (gate.catalogHasThread && !lastCatalogHasThread)) {
                    readyEpoch++
                }
                lastReady = gate.ready
                lastSyncReady = gate.syncReady
                lastCatalogHasThread = gate.catalogHasThread
                mutableState.update { it.copy(focusError=gate.failure) }
                val missingProjection = mutableState.value.let { it.thread == null || it.composer == null }
                if (gate.visible) {
                    // Each intent spends a core receipt: wait out an in-flight connection instead of
                    // spending one on a certain rejection, and re-focus only after a rejected focus
                    // or missing projection *and* a fresh ready/sync/catalog edge so this can never loop.
                    if (!focused && !gate.settling) sendFocus(host)
                    else if (focused && !gate.settling && readyEpoch > focusEpoch && (gate.failure != null || missingProjection)) sendFocus(host)
                } else if (focused) {
                    delay(unfocusDelayMs)
                    sendUnfocus(host)
                }
            }
    }

    private data class Gate(
        val visible: Boolean,
        val ready: Boolean,
        val syncReady: Boolean,
        val settling: Boolean,
        val failure: String?,
        val catalogHasThread: Boolean,
    )

    /**
     * Paired, online and still connecting or syncing. Offline, failed or trust-blocked hosts are not
     * settling: focus is sent at once so K-17 attention still clears, then retried when ready.
     */
    private fun settling(view: HostView?, network: Boolean): Boolean {
        if (view == null) return true
        if (!network || view.auth_state != "paired" || view.update_required || view.trust_proposal != null) return false
        if (view.phase in setOf("failed", "awaiting_trust")) return false
        return !ready(view)
    }

    private fun ready(view: HostView?) = view != null && view.phase == "ready" && view.auth_state == "paired" &&
        view.sync_state in setOf("ready", "stale")

    private fun failure(query: OperationsQuery?): String? {
        val id = focusIntent ?: return null
        val op = query?.data?.items?.find { it.intent_id == id } ?: return null
        return if (op.state == "failed") op.error?.code ?: "failed" else null
    }

    private suspend fun sendFocus(host: CoreHost) {
        val id = UUID.randomUUID().toString()
        focusIntent = id; focused = true; focusEpoch = readyEpoch
        FocusClaim.owner = this
        val ok = send(host) { n, w -> EventFocus(now_ms=n, wall_time_ms=w, intent_id=id, workspace_id=workspaceId, thread_id=threadId, terminal_id=null) }
        if (!ok) focused = false
    }

    private suspend fun sendUnfocus(host: CoreHost) {
        focused = false
        if (FocusClaim.owner !== this) return
        FocusClaim.owner = null
        send(host) { n, w -> EventFocus(now_ms=n, wall_time_ms=w, intent_id=UUID.randomUUID().toString(), workspace_id=null, thread_id=null, terminal_id=null) }
    }

    private suspend fun send(host: CoreHost, event: (Long, Long) -> Event): Boolean = try {
        host.send(event); true
    } catch (e: CancellationException) { throw e }
    catch (_: CoreInputRejected) { false }
    catch (_: Exception) { mutableState.update { it.copy(fatal=true) }; false }

    /** The screen is on display; focus (and so K-17 attention clearing) follows it. */
    fun setVisible(shown: Boolean) {
        // A quick return can cancel delayed unfocus after another surface claimed the slot.
        // Reclaim only on entry, never in response to unrelated host/receipt updates.
        if (shown && !visible.value && FocusClaim.owner !== this) focused = false
        visible.value = shown
    }

    /**
     * Takes the core's focus back after another surface borrowed it while this screen stayed
     * visible (the companion's voice session focuses its own chat to follow the spoken reply).
     */
    fun refocusIfVisible() {
        val host = core ?: return
        if (!visible.value || FocusClaim.owner === this) return
        scope.launch { sendFocus(host) }
    }

    /** Explicit user retry: re-focus reloads the newest page and restarts the live tail. */
    /** S19: hides a message that failed to send (it never reached the host). */
    fun removeFailed(rowId: String) { mutableState.update { it.copy(removed = it.removed + rowId) } }

    fun retry() {
        val id = activeHostId()
        val host = core
        val hostView = host?.hosts?.value?.data?.items?.firstOrNull()
        val hostRow = id?.let { target -> hosts.state.value.rows.find { it.saved.id == target } }
        if (id != null && (state.value.fatal || host == null || hostRow?.fatal == true || !ready(hostView))) {
            hosts.retry(id)
        }
        if (host == null || state.value.fatal || hostRow?.fatal == true) return
        requestedCursor = null
        scope.launch { sendFocus(host) }
    }

    private fun findEvent(event: (Long, Long, String) -> Event) {
        val host = core ?: return
        scope.launch { send(host) { now, wall -> event(now, wall, UUID.randomUUID().toString()) } }
    }

    fun openFind() = findEvent { now, wall, id -> EventChatFindOpen(now_ms = now, wall_time_ms = wall,
        intent_id = id, workspace_id = workspaceId, thread_id = threadId) }
    fun queryFind(query: String, matchCase: Boolean, tools: Boolean) = findEvent { now, wall, id ->
        EventChatFindQuery(now_ms = now, wall_time_ms = wall, intent_id = id, workspace_id = workspaceId,
            thread_id = threadId, query = query, case_sensitive = matchCase, include_tools = tools)
    }
    fun stepFind(direction: String) = findEvent { now, wall, id -> EventChatFindStep(now_ms = now, wall_time_ms = wall,
        intent_id = id, workspace_id = workspaceId, thread_id = threadId, direction = direction) }
    fun closeFind() = findEvent { now, wall, id -> EventChatFindClose(now_ms = now, wall_time_ms = wall,
        intent_id = id, workspace_id = workspaceId, thread_id = threadId) }

    fun loadNewer() {
        val page = state.value.thread?.page ?: return
        if (page.loading || !page.has_newer || page.newer_cursor == null) return
        findEvent { now, wall, id -> EventThreadLoadNewer(now_ms = now, wall_time_ms = wall,
            intent_id = id, workspace_id = workspaceId, thread_id = threadId) }
    }

    fun jumpToLatest() {
        requestedCursor = null
        findEvent { now, wall, id -> EventJumpToLatest(now_ms = now, wall_time_ms = wall, intent_id = id,
            workspace_id = workspaceId, thread_id = threadId) }
    }

    /** Requests the next older page once per cursor; the core rejects overlapping pages anyway. */
    fun loadOlder(force: Boolean = false) {
        val host = core ?: return
        val page = state.value.thread?.page ?: return
        if (!page.has_older || page.loading || page.cursor == null) return
        if (!force && requestedCursor == page.cursor) return
        requestedCursor = page.cursor
        scope.launch {
            send(host) { n, w -> EventThreadLoadOlder(now_ms=n, wall_time_ms=w, intent_id=UUID.randomUUID().toString(),
                workspace_id=workspaceId, thread_id=threadId) }
        }
    }

    /** Stop uses the core's own active turn id; a second tap while stopping is ignored. */
    fun stop() {
        val host = core ?: return
        val current = state.value
        val turn = current.turn ?: return
        if (!current.canStop) return
        mutableState.update { it.copy(stopSending=true) }
        scope.launch {
            try {
                send(host) { n, w -> EventTurnCancel(now_ms=n, wall_time_ms=w, intent_id=UUID.randomUUID().toString(),
                    workspace_id=workspaceId, thread_id=threadId, turn_id=turn.turn_id) }
            } finally { mutableState.update { it.copy(stopSending=false) } }
        }
    }

    /** Image previews for this chat's attachments (fetched through the core, cached on disk). */
    internal val images by lazy { AttachmentImages(scope, { core }, { activeHostId() }) }

    // ---- D-08 composer hooks ----

    /** The composer in the transcript's bottom bar; shares this model's scope, core and lifetime. */
    private val composerModel = lazy { ComposerModel(this, scope) }
    internal val composer: ComposerModel by composerModel

    /** Intent outcomes of the connected host, as the core reports them in `operations`. */
    @OptIn(ExperimentalCoroutinesApi::class)
    internal val operations: Flow<List<Operation>> = connected
        .flatMapLatest { host -> host?.operations?.map { it?.data?.items.orEmpty() } ?: flowOf(emptyList()) }
        .distinctUntilChanged()

    /** The newest outcome of one of this screen's intents. */
    internal fun operation(id: String): Operation? = core?.operations?.value?.data?.items?.find { it.intent_id == id }

    /** The core's newest composer projection, read straight from the host (no collector lag). */
    internal fun latestComposer(): ChatComposerView? = decodeComposer(core?.views?.value?.get(composerSelector))

    /** Queries the read-only provider subagent transcript view from `client_core`. */
    internal suspend fun querySubagent(refs: List<String>): ChatSubagentView? {
        if (refs.isEmpty()) return null
        val host = core ?: connected.filterNotNull().first()
        return try {
            val raw = host.query(subagentSelector(workspaceId, threadId, refs))
            CoreJson.decodeFromJsonElement<SubagentQuery>(raw).data
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
    }

    /** R8: adds ([on]) or removes your [emoji] reaction on [row]'s stored message; optimistic in the core. */
    fun react(row: ChatRow, emoji: String, on: Boolean) {
        if (!reactable(row)) return
        scope.launch {
            dispatch { id, n, w -> EventChatReact(now_ms = n, wall_time_ms = w, intent_id = id, workspace_id = workspaceId, thread_id = threadId,
                message_id = row.message_id ?: row.id, emoji = emoji, on = on) }
        }
    }

    /** Reply: the transcript row to scroll to (a quote's source); the transcript list takes it. */
    internal var revealRequest by androidx.compose.runtime.mutableStateOf<String?>(null)

    /** Scrolls to the row showing [messageId]; false when that message isn't among the loaded rows. */
    fun reveal(messageId: String): Boolean {
        val row = replySourceRow(messageId, state.value.thread?.rows.orEmpty()) ?: return false
        revealRequest = row.id
        return true
    }

    /**
     * The paired device a quote came from when it isn't this chat's own (as on iOS): its
     * `host_id` is the source runtime id, matched against each saved host's runtime id.
     */
    fun replyDevice(reply: ChatReplyTo, devices: List<Pair<String?, String>> = replyDevices.value): String? =
        replyQuoteDevice(reply.host_id, ownRuntimeId(), devices)

    /** This chat's own device runtime id: the browsed host's view, else its row in the paired-host list. */
    private fun ownRuntimeId(): String? = state.value.browse.host?.runtime_id
        ?: activeHostId()?.let { id -> hosts.state.value.rows.find { it.saved.id == id }?.view?.runtime_id }

    /** Paired devices as (runtime id, label), live: a device's runtime id arrives once its core reports in. */
    val replyDevices: StateFlow<List<Pair<String?, String>>> = hosts.state
        .map { s -> s.rows.map { it.view?.runtime_id to it.saved.label } }
        .distinctUntilChanged()
        .stateIn(scope, SharingStarted.Eagerly, hosts.state.value.rows.map { it.view?.runtime_id to it.saved.label })

    /** Streams a large draft attachment's bytes into `client_core`'s out-of-state blob store. */
    internal suspend fun stageDraftBlob(localId: String, bytes: ByteArray): Boolean {
        val host = core ?: return false
        return try {
            stageDraftAttachmentBytes(host, localId, bytes)
            true
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            false
        }
    }

    internal suspend fun stageDraftVideo(localId: String, video: PickedVideo): Int {
        val host = core ?: throw java.io.IOException("Host unavailable")
        try {
            val encoder = java.util.Base64.getEncoder()
            return readDraftVideo(video) { offset, bytes ->
                stageDraftAttachmentChunk(host, localId, offset, encoder.encodeToString(bytes))
            }
        } catch (e: Exception) {
            dropDraftBlob(localId, host)
            throw e
        }
    }

    internal suspend fun dropDraftBlob(localId: String, host: CoreHost? = core) {
        if (host == null) return
        withContext(NonCancellable) {
            try { stageDraftAttachmentChunk(host, localId, 0, "") } catch (_: Exception) { }
        }
    }

    /**
     * Sends one chat intent with a fresh id and returns its operation. A call the core refuses
     * outright (malformed or over a size limit; state unchanged) comes back as a failed operation
     * with `invalid_input` / `resource_limit`; null means there is no connected core at all.
     */
    internal suspend fun dispatch(build: (id: String, now: Long, wall: Long) -> Event): Operation? {
        val host = core ?: return null
        val id = UUID.randomUUID().toString()
        try { host.send { n, w -> build(id, n, w) } }
        catch (e: CancellationException) { throw e }
        catch (e: CoreInputRejected) {
            return Operation(id, "failed", LocalError(code=if (e.status == 5) "resource_limit" else "invalid_input", message=""))
        } catch (_: Exception) { mutableState.update { it.copy(fatal=true) }; return null }
        return host.operations.value?.data?.items?.find { it.intent_id == id } ?: Operation(id, "pending", null)
    }

    // ---- K-11 rendering utilities (pure core queries; work offline) ----

    override fun cachedMarkdown(text: String): RenderResult<List<MarkdownNode>>? = renders.markdown[text]
    override suspend fun markdown(text: String): RenderResult<List<MarkdownNode>> = renders.markdown[text] ?: run {
        val result = utility<MarkdownQuery, List<MarkdownNode>>(buildJsonObject { put("utility", "markdown"); put("text", text) }.toString()) { it.data?.nodes }
        if (result != null) renders.markdown[text] = result
        result ?: RenderResult(null)
    }

    /** Streaming tail render: uses `streaming: true` (stable hold + optimistic inline styles) and skips LRU cache insertion. */
    override suspend fun markdownStreaming(text: String): RenderResult<List<MarkdownNode>> =
        renders.markdown[text] ?: (utility<MarkdownQuery, List<MarkdownNode>>(
            buildJsonObject { put("utility", "markdown"); put("text", text); put("streaming", true) }.toString(),
        ) { it.data?.nodes } ?: RenderResult(null))

    override fun cachedHighlight(code: String, language: String): RenderResult<List<RenderSpan>>? = renders.highlight[language + "\u0000" + code]
    override suspend fun highlight(code: String, language: String): RenderResult<List<RenderSpan>> = renders.highlight[language + "\u0000" + code] ?: run {
        val result = utility<HighlightQuery, List<RenderSpan>>(buildJsonObject { put("utility", "highlight"); put("text", code); put("language", language) }.toString()) { it.data?.spans }
        if (result != null) renders.highlight[language + "\u0000" + code] = result
        result ?: RenderResult(null)
    }

    /** Streaming code-block highlight: skips LRU insertion so ephemeral code prefixes never evict settled blocks. */
    override suspend fun highlightStreaming(code: String, language: String): RenderResult<List<RenderSpan>> =
        renders.highlight[language + "\u0000" + code]
            ?: (utility<HighlightQuery, List<RenderSpan>>(
                buildJsonObject { put("utility", "highlight"); put("text", code); put("language", language) }.toString(),
            ) { it.data?.spans } ?: RenderResult(null))

    fun cachedDiff(text: String): RenderResult<DiffView>? = renders.diff[text]
    suspend fun diff(text: String): RenderResult<DiffView> = renders.diff[text] ?: run {
        val result = utility<DiffQuery, DiffView>(buildJsonObject { put("utility", "diff"); put("text", text) }.toString()) { it.data }
        if (result != null) renders.diff[text] = result
        result ?: RenderResult(null)
    }

    /** D-07: locates each file record of a (possibly large) VERDE_DIFF_V2 body so files render one at a time. */
    fun cachedDiffIndex(text: String): RenderResult<DiffIndexView>? = renders.diffIndex[text]
    suspend fun diffIndex(text: String): RenderResult<DiffIndexView> = renders.diffIndex[text] ?: run {
        val selector = buildJsonObject { put("utility", "diff_index"); put("text", text) }.toString()
        val result = utility<DiffIndexQuery, DiffIndexView>(selector, MAX_INDEX_SELECTOR) { it.data }
        if (result != null) renders.diffIndex[text] = result
        result ?: RenderResult(null)
    }

    /** Stateless `client_core` utility query (e.g. `mention_search`, `mention_expand`, `mention_parse`). */
    internal suspend fun renderUtility(selector: String): JsonElement? {
        if (selector.length > MAX_INDEX_SELECTOR) return null
        val host = core
        return try {
            if (host != null) {
                host.renderQuery(selector)
            } else if (directRender == null) {
                null
            } else {
                withContext(Dispatchers.Default) {
                    CoreJson.parseToJsonElement(directRender(selector).decodeToString())
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
    }

    private suspend inline fun <reified Q, T> utility(selector: String, limit: Int = MAX_RENDER_SELECTOR, crossinline data: (Q) -> T?): RenderResult<T>? {
        if (selector.length > limit) return RenderResult(null)
        val host = core
        return try {
            val response = if (host != null) {
                host.renderQuery(selector)
            } else if (directRender == null) {
                return null
            } else {
                withContext(Dispatchers.Default) {
                    CoreJson.parseToJsonElement(directRender(selector).decodeToString())
                }
            }
            withContext(Dispatchers.Default) { RenderResult(data(CoreJson.decodeFromJsonElement<Q>(response))) }
        } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
    }

    override fun onCleared() {
        if (composerModel.isInitialized()) composer.flushDetached()
        val host = core
        val findActive = state.value.thread?.find?.active == true
        if (findActive && host != null) {
            detached.launch {
                try {
                    host.send { n, w -> EventChatFindClose(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(),
                        workspace_id = workspaceId, thread_id = threadId) }
                } catch (_: Exception) { }
            }
        }
        if (focused && host != null && FocusClaim.owner === this) {
            FocusClaim.owner = null
            // Detached so the unfocus still reaches the core after this model's scope is gone.
            detached.launch {
                try {
                    host.send { n, w -> EventFocus(now_ms=n, wall_time_ms=w, intent_id=UUID.randomUUID().toString(),
                        workspace_id=null, thread_id=null, terminal_id=null) }
                } catch (_: Exception) { }
            }
        }
        focused = false
        scope.cancel()
    }

    companion object {
        const val UNFOCUS_DELAY_MS = 500L
        /** The core caps utility input at 64 KiB; larger bodies render as plain text. */
        const val MAX_RENDER_SELECTOR = 72 * 1024
        /** `diff_index` only frames records; the core bounds it by the 1 MiB query selector. */
        const val MAX_INDEX_SELECTOR = 1024 * 1024
        private val detached = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    }
}

/** A finished render query; `value == null` means "render the source text as-is". */
internal class RenderResult<T>(val value: T?)

/** Bounded LRU caches keyed by source text, owned by one transcript screen. */
internal class RenderCache(max: Int = 256) {
    val markdown = lru<RenderResult<List<MarkdownNode>>>(max)
    val highlight = lru<RenderResult<List<RenderSpan>>>(max / 4)
    val diff = lru<RenderResult<DiffView>>(max / 8)
    val diffIndex = lru<RenderResult<DiffIndexView>>(max / 16)
    private fun <V> lru(size: Int) = object : LinkedHashMap<String, V>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, V>?) = this.size > size
    }
}
