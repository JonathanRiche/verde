package dev.verdeai.core

import kotlinx.coroutines.*
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.Base64
import kotlinx.serialization.json.decodeFromJsonElement
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.security.SecureRandom

/** Injectable boundary; implementations must never include payloads in exceptions. */
interface CoreBridge {
    fun create(config: ByteArray): Long
    fun handle(host: Long, event: ByteArray): ByteArray
    fun query(host: Long, selector: String): ByteArray
    fun free(host: Long)
    /** Stateless K-11 rendering query (safe off the serial core thread); null falls back to [query]. */
    fun renderQuery(selector: String): ByteArray? = null
}

class CoreFailure(val status: Int) : Exception("core_call_failed")
class CoreInputRejected(val status: Int) : Exception("core_input_rejected")

object JniCoreBridge : CoreBridge {
    override fun create(config: ByteArray): Long {
        val status = IntArray(1)
        val host = Native.hostNew(config, status)
        if (status[0] != 0 || host == 0L) throw CoreFailure(status[0])
        return host
    }
    override fun handle(host: Long, event: ByteArray): ByteArray {
        val status = IntArray(1)
        val bytes = Native.hostHandle(host, event, status)
        if (status[0] != 0 || bytes == null) throw CoreFailure(status[0])
        return bytes
    }
    override fun query(host: Long, selector: String): ByteArray {
        val status = IntArray(1)
        val bytes = Native.hostQuery(host, selector.encodeToByteArray(), status)
        if (status[0] != 0 || bytes == null) throw CoreFailure(status[0])
        return bytes
    }
    override fun renderQuery(selector: String): ByteArray {
        val status = IntArray(1)
        val bytes = Native.renderQuery(selector.encodeToByteArray(), status)
        if (status[0] != 0 || bytes == null) throw CoreFailure(status[0])
        return bytes
    }
    override fun free(host: Long) = Native.hostFree(host)
}

/** One dedicated thread owns every call, including construction, queries and destruction. */
class CoreHost private constructor(
    private val core: CoreBridge,
    private val dispatcher: ExecutorCoroutineDispatcher,
    private val handle: Long,
    private val executor: EffectExecutor,
    private val terminalBridge: TerminalBridge,
    private val traceMetadata: ((String) -> Unit)?,
) {
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val summaryEffects = mutableSetOf<String>()
    private val responses = SummaryResponseQueue(scope) { completion, received, kind ->
        if (!closed) completeNow(completion, received, kind)
    }
    private val tracedRequests = mutableMapOf<String, Pair<String, Long>>()
    private var lastNowMs = 0L
    private var closed = false
    private val closing = AtomicBoolean(false)
    private val mutableViews = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
    val views: StateFlow<Map<String, JsonElement>> = mutableViews.asStateFlow()
    private val mutableHosts = MutableStateFlow<HostsQuery?>(null)
    val hosts = mutableHosts.asStateFlow()
    /** Intent outcomes; announced only when a receipt is added, settled or evicted. */
    private val mutableOperations = MutableStateFlow<OperationsQuery?>(null)
    val operations = mutableOperations.asStateFlow()
    /** Resumable downloads, up to four times a second while bytes arrive. */
    private val mutableDownloads = MutableStateFlow<DownloadsView?>(null)
    val downloads: StateFlow<DownloadsView?> = mutableDownloads.asStateFlow()
    private val mutableHome = MutableStateFlow<HomeQuery?>(null)
    val home = mutableHome.asStateFlow()
    /** The core's one "needs you" set (A5-9): every badge reads `needs_you` / `needs` from here. */
    private val mutableAttention = MutableStateFlow<AttentionQuery?>(null)
    val attention = mutableAttention.asStateFlow()
    private val mutableWorkspaces = MutableStateFlow<WorkspacesQuery?>(null)
    val workspaces = mutableWorkspaces.asStateFlow()
    data class SharedSnapshot(
        val hosts: HostsQuery? = null,
        val home: HomeQuery? = null,
        val workspaces: WorkspacesQuery? = null,
        val attention: AttentionQuery? = null,
    )
    private val mutableShared = MutableStateFlow(SharedSnapshot())
    /** Atomic bundle of host/home/workspaces/attention from each committed core batch. */
    val shared: StateFlow<SharedSnapshot> = mutableShared.asStateFlow()
    private val mutableFailure = MutableStateFlow<Boolean>(false)
    val failed: StateFlow<Boolean> = mutableFailure.asStateFlow()
    // Touched only on the core thread. Output for an unregistered terminal reports `unavailable`.
    private val terminals = HashMap<String, TerminalVt>()

    init {
        executor.attach(::complete)
    }

    private fun monotonicNow(): Long {
        val current = executor.now().coerceAtLeast(lastNowMs)
        lastNowMs = current
        return current
    }

    private fun complete(completion: Completion) {
        val received = System.nanoTime()
        scope.launch {
            if (closed) return@launch
            try {
                // Completions construct immutable events; stamp again when actually dispatched
                // so deferred summaries cannot send an older clock value into the core.
                val event = completion(monotonicNow(), executor.wall())
                responses.submit(completion, received, event is EventHttpResponse && summaryEffects.remove(event.effect_id))
            } catch (error: Exception) { fail(error) }
        }
    }

    private fun completeNow(completion: Completion, received: Long, kind: String) {
        traceMetadata?.invoke("response_kind=$kind queue_ms=${(System.nanoTime()-received)/1_000_000}")
        try { dispatch(completion(monotonicNow(), executor.wall())) }
        catch (_: CoreInputRejected) { /* Stale or out-of-window completion: leave host alive. */ }
        catch (error: Exception) { fail(error) }
    }

    /**
     * Registers a VT for [id]'s `terminal_output` (terminal.md: one serialized executor per handle).
     * Device replies are routed back through `terminal_reply` unless [replies] is false.
     */
    suspend fun openTerminal(id: String, replies: Boolean = true): TerminalVt = withContext(dispatcher) {
        check(!closed) { "host_closed" }
        register(id, replies)
    }

    private fun register(id: String, replies: Boolean): TerminalVt {
        val vt = TerminalVt(terminalBridge, onReply = { bytes -> if (replies) reply(id, bytes) })
        terminals.put(id, vt)?.let { old -> scope.launch { old.close() } }
        return vt
    }

    /** Detaches the pump (the daemon session keeps running) and frees the local VT. */
    fun closeTerminal(id: String, vt: TerminalVt) {
        scope.launch {
            if (terminals[id] === vt) {
                terminals.remove(id)
                if (!closed) try { dispatch(EventTerminalDetach(now_ms=monotonicNow(), wall_time_ms=executor.wall(),
                    intent_id=java.util.UUID.randomUUID().toString(), terminal_id=id)) }
                catch (_: CoreInputRejected) {} catch (error: Exception) { fail(error) }
            }
            vt.close()
        }
    }

    /**
     * Sends `terminal_create` and returns the new session's terminal ID. Every committed change
     * lists all terminal selectors, so the only new selector after this batch is that row.
     */
    suspend fun createTerminal(replies: Boolean, event: (Long, Long) -> EventTerminalCreate): Pair<String, TerminalVt>? = withContext(dispatcher) {
        check(!closed) { "host_closed" }
        val before = mutableViews.value.keys.filter { it.startsWith("terminal:") }.toSet()
        try { dispatch(event(monotonicNow(), executor.wall())) }
        catch (e: CoreInputRejected) { throw e } catch (error: Exception) { fail(error); throw CoreFailure(-1) }
        val id = mutableViews.value.filterKeys { it.startsWith("terminal:") && it !in before }.values.firstNotNullOfOrNull {
            CoreJson.decodeFromJsonElement(TerminalQuery.serializer(), it).data?.terminal_id
        } ?: return@withContext null
        // Registered in the same core-thread turn, so the first output cannot miss the VT.
        id to register(id, replies)
    }

    /** This handle's `terminal:<id>` view, re-read on every coalesced invalidation. */
    fun terminalView(id: String): Flow<TerminalView?> {
        val selector = terminalSelector(id)
        return views.map { it[selector] }.distinctUntilChanged().map { element ->
            element?.let { CoreJson.decodeFromJsonElement(TerminalQuery.serializer(), it).data }
        }
    }

    private suspend fun reply(id: String, bytes: ByteArray) {
        try { send { n, w -> EventTerminalReply(now_ms=n, wall_time_ms=w, terminal_id=id,
            bytes_base64=java.util.Base64.getEncoder().encodeToString(bytes)) } }
        // Not ready/attached (or oversized): the reply is dropped rather than replayed later.
        catch (_: CoreInputRejected) {} catch (_: CoreFailure) {} catch (_: IllegalStateException) {}
    }

    /** Core thread: resolve the grid size (terminal.md: query the view before recreating the VT). */
    private fun terminalOutput(effect: EffectTerminalOutput) {
        fun applied(result: TerminalApplied) = complete { n, w -> EventTerminalApplied(now_ms=n, wall_time_ms=w,
            effect_id=effect.effect_id, generation=effect.generation, terminal_id=effect.terminal_id,
            grid_revision=result.gridRevision, error=result.error) }
        val vt = terminals[effect.terminal_id]
            ?: return applied(TerminalApplied("0", PlatformFailure(PlatformFailureCode.unavailable)))
        val view = CoreJson.decodeFromString<TerminalQuery>(core.query(handle, terminalSelector(effect.terminal_id)).decodeToString()).data
        val bytes = java.util.Base64.getDecoder().decode(effect.bytes_base64)
        scope.launch {
            val started = System.nanoTime()
            val result = try { vt.apply(effect.reset, bytes, view?.cols ?: 80, view?.rows ?: 24) }
                catch (e: CancellationException) { if (closed) throw e; TerminalApplied("0", PlatformFailure(PlatformFailureCode.unavailable)) }
            executor.recordTerminalTiming(TerminalTimingStage.OutputApply, started)
            applied(result)
        }
    }

    suspend fun send(event: (Long, Long) -> Event) = withContext(dispatcher) {
        check(!closed) { "host_closed" }
        try { dispatch(event(monotonicNow(), executor.wall())) }
        catch (e: CoreInputRejected) { throw e } catch (error: Exception) { fail(error); throw CoreFailure(-1) }
    }

    /** D-12: the body fetched for a succeeded `file_open` intent, once; memory only. */
    fun takeFile(intentId: String): FileBody? = executor.files.take(intentId)
    fun discardFile(intentId: String) = executor.discardFile(intentId)

    suspend fun query(selector: String): JsonElement = withContext(dispatcher) {
        check(!closed) { "host_closed" }
        try { read(selector) }
        catch (_: Exception) { throw CoreFailure(-1) }
    }

    /** Stateless K-11 rendering utility query (markdown, highlight, diff, diff_index) off the serial core thread. */
    suspend fun renderQuery(selector: String): JsonElement {
        check(!closed) { "host_closed" }
        val direct = withContext(Dispatchers.Default) {
            try { core.renderQuery(selector)?.let { CoreJson.parseToJsonElement(it.decodeToString()) } }
            catch (_: Exception) { throw CoreFailure(-1) }
        }
        return direct ?: query(selector)
    }

    /**
     * Re-reads Home and Workspaces after an open chat's turn or approval changes. The core folds the
     * live chat turn into those projections (a resolved approval clears "needs you" at once), but
     * only announces them on sync changes, so a focused chat would otherwise leave them stale.
     */
    suspend fun refreshShared() = withContext(dispatcher) {
        if (closed) return@withContext
        try {
            val home = read("home")
            val workspaces = read("workspaces")
            val attention = read("attention")
            val decodedHome = CoreJson.decodeFromJsonElement<HomeQuery>(home)
            val decodedWorkspaces = CoreJson.decodeFromJsonElement<WorkspacesQuery>(workspaces)
            val decodedAttention = CoreJson.decodeFromJsonElement<AttentionQuery>(attention)
            mutableHome.value = decodedHome
            mutableWorkspaces.value = decodedWorkspaces
            mutableAttention.value = decodedAttention
            mutableShared.value = SharedSnapshot(
                hosts = mutableHosts.value,
                home = decodedHome,
                workspaces = decodedWorkspaces,
                attention = decodedAttention,
            )
            mutableViews.value = mutableViews.value + mapOf("home" to home, "workspaces" to workspaces, "attention" to attention)
        } catch (_: Exception) { }
    }

    /** Core thread only: per `thread:` selector, the rows a `thread_live:` answer may build on. */
    private class LiveBase(val rows: List<JsonElement>, val from: Int, val digest: String)
    private val liveBases = HashMap<String, LiveBase>()

    /**
     * A chat's `thread:` view without re-reading every loaded row on each streamed page: the core's
     * `thread_live:` returns only the rows from `live_from` and a digest of the rows before it.
     * When both match what the previous full read reported, those earlier rows are reused as is;
     * otherwise this reads the full view. Either way the result equals a fresh `thread:` read.
     */
    private fun threadView(selector: String): JsonElement {
        val liveSelector = "thread_live:" + selector.removePrefix(THREAD)
        var prefetchedLive: JsonElement? = null
        var prefetchedData: LiveData? = null
        liveBases[selector]?.let { base ->
            val live = read(liveSelector)
            val data = liveData(live)
            if (data != null && data.from == base.from && data.digest == base.digest) {
                val view = JsonObject(data.view - "live_from" - "prefix_digest" + ("rows" to JsonArray(base.rows + data.rows)))
                return JsonObject(live.jsonObject + ("data" to view))
            }
            prefetchedLive = live
            prefetchedData = data
        }
        // When `live_from == 0` (e.g. a Turn #1 running thread with no committed rows), the
        // `thread_live:` answer already carries every row; skip the redundant full `thread:` read.
        val liveHit = prefetchedLive
        val liveMeta = prefetchedData
        if (liveHit != null && liveMeta != null && liveMeta.from == 0) {
            liveBases[selector] = LiveBase(emptyList(), 0, liveMeta.digest)
            val view = JsonObject(liveMeta.view - "live_from" - "prefix_digest")
            return JsonObject(liveHit.jsonObject + ("data" to view))
        }
        val full = read(selector)
        val data = liveMeta ?: liveData(read(liveSelector))
        val rows = ((full as? JsonObject)?.get("data") as? JsonObject)?.get("rows") as? JsonArray
        if (data != null && rows != null && data.from <= rows.size) liveBases[selector] = LiveBase(rows.subList(0, data.from), data.from, data.digest)
        else liveBases.remove(selector)
        return full
    }

    private class LiveData(val view: JsonObject, val rows: JsonArray, val from: Int, val digest: String)
    private fun liveData(live: JsonElement): LiveData? {
        val view = (live as? JsonObject)?.get("data") as? JsonObject ?: return null
        val rows = view["rows"] as? JsonArray ?: return null
        val from = (view["live_from"] as? JsonPrimitive)?.content?.toIntOrNull() ?: return null
        val digest = (view["prefix_digest"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
        return LiveData(view, rows, from, digest)
    }

    private fun read(selector: String): JsonElement {
        val trace = traceMetadata != null
        val started = System.nanoTime()
        val bytes = core.query(handle, selector)
        val queried = System.nanoTime()
        val result = CoreJson.parseToJsonElement(bytes.decodeToString())
        if (trace) {
            val kind = when {
                selector.startsWith("thread:") -> "thread"
                selector.startsWith("thread_live:") -> "thread_live"
                selector.startsWith("composer:") -> "composer"
                selector in setOf("hosts", "operations", "home", "workspaces", "attention", "manage") -> selector
                else -> "utility"
            }
            traceMetadata?.invoke("query_kind=$kind native_ms=${(queried-started)/1_000_000} decode_ms=${(System.nanoTime()-queried)/1_000_000} bytes=${bytes.size}")
        }
        return result
    }

    private fun dispatch(event: Event) {
        val started = System.nanoTime()
        val trace = traceMetadata != null
        if (trace && event is EventHttpResponse && (event.error != null || event.status !in 200..299)) {
            traceMetadata?.invoke("http_status=${event.status} failure=${event.error?.kind} code=${event.error?.code}")
        }
        if (trace && event is EventHttpResponse) tracedRequests.remove(event.effect_id)?.let { (kind, start) ->
            traceMetadata?.invoke("rpc_kind=$kind elapsed_ms=${(started-start)/1_000_000} status=${event.status} failure=${event.error?.code}")
        }
        val eventKind = when (event) {
            is EventDraftSet -> "draft"
            is EventSend -> "send"
            is EventFollowupSubmit -> "followup"
            is EventHttpResponse -> "http"
            is EventWsMessage -> "socket"
            else -> "other"
        }
        val encodedEvent = CoreJson.encodeToString<Event>(event).encodeToByteArray()
        val bytes = try {
            core.handle(handle, encodedEvent)
        } catch (e: CoreFailure) {
            traceMetadata?.invoke("core_rejected event=$eventKind bytes=${encodedEvent.size} status=${e.status}")
            // Only a rejected call (before any effects) is recoverable. Decode,
            // query and effect failures must still tear down the host. A resource
            // limit also rolls the transaction back (e.g. the 32 terminal records).
            if (e.status == 1 || e.status == 4 || e.status == 5) throw CoreInputRejected(e.status)
            throw e
        }
        if (event is EventTerminalInput) executor.recordTerminalTiming(TerminalTimingStage.InputHandle, started)
        val handled = System.nanoTime()
        var queries = 0
        val batch = CoreJson.decodeFromString<EffectBatch>(bytes.decodeToString())
        check(batch.api_version == 1L) { "unsupported_core_revision" }
        for (effect in batch.effects) {
            if (effect is EffectStateChanged) {
                if (effect.scopes.isEmpty()) continue
                val updated = mutableViews.value.toMutableMap()
                var nextHosts = mutableHosts.value
                var nextOperations = mutableOperations.value
                var nextHome = mutableHome.value
                var nextAttention = mutableAttention.value
                var nextWorkspaces = mutableWorkspaces.value
                var nextDownloads = mutableDownloads.value
                var hostsChanged = false
                var operationsChanged = false
                var homeChanged = false
                var attentionChanged = false
                var workspacesChanged = false
                var wiped = false
                // Decode every changed scope before publishing so subscribers never observe
                // `hosts.sync_state == "ready"` paired with stale/empty home or workspaces.
                effect.scopes.forEach {
                    // The other scopes answer empty after a wipe, and their readers need that to clear.
                    if (wiped && (it.startsWith(THREAD) || it in KEPT_AFTER_WIPE)) return@forEach
                    queries++
                    val snapshot = if (it.startsWith(THREAD)) threadView(it) else read(it)
                    // Unchanged rows are not decoded, drawn or cached again.
                    if (it in LISTS && sameData(updated[it], snapshot)) return@forEach
                    if (it == "hosts") {
                        val hosts = CoreJson.decodeFromJsonElement<HostsQuery>(snapshot)
                        if (hosts.data?.items?.any { host -> host.auth_state == "signing_out" || host.auth_state == "signed_out" } == true) {
                            // A core-driven wipe also retires any platform-cached projections.
                            wiped = true
                            val ops = updated["operations"]
                            updated.clear()
                            liveBases.clear()
                            if (ops != null) updated["operations"] = ops
                            executor.files.clear()
                            nextHome = null; homeChanged = true
                            nextAttention = null; attentionChanged = true
                            nextWorkspaces = null; workspacesChanged = true
                            nextDownloads = null
                        }
                        nextHosts = hosts; hostsChanged = true
                    }
                    updated[it] = snapshot
                    when (it) {
                        "operations" -> { nextOperations = CoreJson.decodeFromJsonElement<OperationsQuery>(snapshot); operationsChanged = true }
                        "downloads" -> nextDownloads = CoreJson.decodeFromJsonElement<DownloadsQuery>(snapshot).data
                        "home" -> if (!wiped) { nextHome = CoreJson.decodeFromJsonElement<HomeQuery>(snapshot); homeChanged = true }
                        "attention" -> if (!wiped) { nextAttention = try { CoreJson.decodeFromJsonElement<AttentionQuery>(snapshot) } catch (_: Exception) { nextAttention }; attentionChanged = true }
                        "workspaces" -> if (!wiped) { nextWorkspaces = CoreJson.decodeFromJsonElement<WorkspacesQuery>(snapshot); workspacesChanged = true }
                    }
                }
                if (operationsChanged) mutableOperations.value = nextOperations
                if (homeChanged) mutableHome.value = nextHome
                if (attentionChanged) mutableAttention.value = nextAttention
                if (workspacesChanged) mutableWorkspaces.value = nextWorkspaces
                if (hostsChanged) mutableHosts.value = nextHosts
                // After the hosts: a download that ends with its pairing must be seen as that.
                mutableDownloads.value = nextDownloads
                if (hostsChanged || homeChanged || attentionChanged || workspacesChanged) {
                    mutableShared.value = SharedSnapshot(
                        hosts = nextHosts,
                        home = nextHome,
                        workspaces = nextWorkspaces,
                        attention = nextAttention,
                    )
                }
                mutableViews.value = updated.toMap()
            } else if (effect is EffectTerminalOutput) terminalOutput(effect)
            else {
                if (effect is EffectHttpCancel) {
                    summaryEffects.remove(effect.request_id)
                    tracedRequests.remove(effect.request_id)
                }
                if (effect is EffectHttpRequest) {
                    val method = try { effect.body_base64?.let { CoreJson.parseToJsonElement(Base64.getDecoder().decode(it).decodeToString()).jsonObject["method"]?.jsonPrimitive?.content } } catch (_: Exception) { null }
                    if (method == "git.changes.summary") summaryEffects.add(effect.effect_id)
                    val kind = when (method) {
                        "git.changes.summary", "git.changes.status", "chat.thread.get", "chat.message.list", "chat.turn.tail", "chat.thread.list", "provider.models.list", "core.snapshot", "core.changes", "daemon.changes", "chat.catalog.list" -> method
                        else -> "other"
                    }
                    if (trace && tracedRequests.size < 512) tracedRequests[effect.effect_id] = kind to System.nanoTime()
                }
                executor.execute(effect)
            }
        }
        if (trace) traceMetadata?.invoke("core_event=$eventKind handle_ms=${(handled-started)/1_000_000} publish_ms=${(System.nanoTime()-handled)/1_000_000} queries=$queries")
        if (event is EventTerminalInput) executor.recordTerminalTiming(TerminalTimingStage.InputDispatch, started)
    }

    private fun fail(error: Exception) {
        // Never include exception messages or stacks: serializers may include payloads.
        val kind = when (error) {
            is CoreInputRejected -> "input_rejected"
            is CoreFailure -> "native"
            is kotlinx.serialization.SerializationException -> "decode"
            is CancellationException -> "cancelled"
            is IllegalStateException -> "state"
            else -> "platform"
        }
        val status = when (error) {
            is CoreInputRejected -> error.status
            is CoreFailure -> error.status
            else -> null
        }
        traceMetadata?.invoke("core_failure kind=$kind status=$status")
        mutableFailure.value = true
        if (!closed) { closed = true; executor.close(); core.free(handle); closeTerminals() }
    }

    private fun closeTerminals() {
        val open = terminals.values.toList()
        terminals.clear()
        open.forEach { vt -> CoroutineScope(Dispatchers.Default).launch { vt.close() } }
    }

    suspend fun close() {
        if (!closing.compareAndSet(false, true)) return
        try {
            withContext(NonCancellable + dispatcher) {
                if (!closed) {
                    try { dispatch(EventShutdown(now_ms = monotonicNow(), wall_time_ms = executor.wall())) }
                    finally { closed = true; executor.close(); core.free(handle); closeTerminals() }
                }
            }
        } finally {
            scope.cancel()
            dispatcher.close()
        }
    }

    companion object {
        private const val THREAD = "thread:"
        /** The chat lists can be hundreds of rows, and every envelope carries a new revision. */
        private val LISTS = setOf("home", "workspaces", "attention", "manage")
        /** Whether two envelopes differ in their revision only. */
        private fun sameData(old: JsonElement?, new: JsonElement): Boolean =
            old is JsonObject && new is JsonObject && old - "revision" == new - "revision"
        /** Views the core still answers from what it held before a sign-out. */
        private val KEPT_AFTER_WIPE = setOf("home", "workspaces", "attention", "manage", "peer_intro")
        suspend fun create(config: Config, executor: EffectExecutor, core: CoreBridge = JniCoreBridge,
            terminals: TerminalBridge = JniTerminalBridge, traceMetadata: ((String) -> Unit)? = null): CoreHost {
            val dispatcher = Executors.newSingleThreadExecutor { r -> Thread(r, "verde-core") }.asCoroutineDispatcher()
            var allocated = 0L
            try {
                val random = SecureRandom()
                val nonce = ByteArray(16).also(random::nextBytes).joinToString("") { "%02x".format(it) }
                val session = config.copy(session_nonce = nonce, jitter_seed = random.nextLong().toULong())
                val handle = withContext(dispatcher) {
                    core.create(CoreJson.encodeToString(session).encodeToByteArray()).also { allocated = it }
                }
                return CoreHost(core, dispatcher, handle, executor, terminals, traceMetadata)
            } catch (_: Exception) {
                withContext(NonCancellable + dispatcher) { if (allocated != 0L) core.free(allocated) }
                dispatcher.close(); executor.close(); throw CoreFailure(-1)
            }
        }
    }
}

/** Core-thread-only queue. A running JNI call is atomic; waiting summaries yield to chat/input. */
internal class SummaryResponseQueue(
    private val scope: CoroutineScope,
    private val dispatch: (Completion, Long, String) -> Unit,
) {
    private val pending = ArrayDeque<Pair<Completion, Long>>()
    private var drain: Job? = null
    fun submit(completion: Completion, received: Long, summary: Boolean) {
        if (!summary) { dispatch(completion, received, "foreground"); return }
        pending.addLast(completion to received)
        if (drain?.isActive != true) drain = scope.launch {
            while (pending.isNotEmpty()) {
                // Leave a scheduling opportunity for newly arrived chat loads, focus and input.
                delay(1)
                val (next, arrival) = pending.removeFirst()
                dispatch(next, arrival, "git_summary")
            }
        }
    }
}
