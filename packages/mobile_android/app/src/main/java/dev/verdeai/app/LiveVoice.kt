package dev.verdeai.app

import android.content.Context
import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.*
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import java.util.UUID
import java.util.concurrent.TimeUnit

/*
 * Phase 2: a live, full-duplex voice conversation with the Companion through xAI Grok Voice,
 * OpenAI Realtime or Gemini Live. The desktop keeps the API keys and mints a short-lived token
 * per session (core `voice_session_create`); the phone opens the provider WebSocket itself and
 * runs the voice model's tools against the companion. Tokens, audio and transcripts are never logged.
 */

internal enum class LivePhase { Off, Connecting, Live, Reconnecting, Failed }

internal data class LiveCaption(val user: Boolean, val text: String, val open: Boolean = false)

internal data class LiveUi(
    val phase: LivePhase = LivePhase.Off,
    val provider: String = "",
    val voice: String = "",
    val muted: Boolean = false,
    val error: String? = null,
    val captions: List<LiveCaption> = emptyList(),
    /** The failure's code, so the UI can offer its repair instead of Retry. */
    val errorCode: String? = null,
) {
    val active get() = phase == LivePhase.Connecting || phase == LivePhase.Live || phase == LivePhase.Reconnecting
    /** S9: a missing or rejected provider key is fixed in Companion settings, not by trying again. */
    val needsSettings get() = phase == LivePhase.Failed && liveNeedsSettings(errorCode)
}

internal fun liveNeedsSettings(code: String?) = code == "voice_not_configured" || code == "voice_key_rejected"

internal const val LIVE_CAPTIONS = 8
internal const val LIVE_SILENCE_MS = 120_000L

/** Captions after one provider event (pure, unit tested): assistant deltas grow one open caption. */
internal fun liveCaptions(captions: List<LiveCaption>, event: LiveEvent): List<LiveCaption> {
    val next = when (event) {
        is LiveEvent.UserText -> {
            val open = captions.indexOfLast { it.user && it.open }
            when {
                open >= 0 -> captions.mapIndexed { i, c -> if (i == open) c.copy(text = event.text.trim().ifEmpty { c.text }, open = false) else c }
                event.text.isBlank() -> captions
                else -> captions + LiveCaption(true, event.text.trim())
            }
        }
        is LiveEvent.UserPartial -> {
            val open = captions.indexOfLast { it.user && it.open }
            if (open >= 0) captions.mapIndexed { i, c -> if (i == open) c.copy(text = if (event.cumulative) event.text else c.text + event.text) else c }
            else if (event.text.isBlank()) captions else captions + LiveCaption(true, event.text.trimStart(), open = true)
        }
        is LiveEvent.AssistantText -> {
            val last = captions.lastOrNull()
            if (last != null && !last.user && last.open) captions.dropLast(1) + last.copy(text = last.text + event.delta)
            else if (event.delta.isBlank()) captions else captions + LiveCaption(false, event.delta.trimStart(), open = true)
        }
        LiveEvent.TurnDone, LiveEvent.Interrupted -> captions.map { it.copy(open = false) }
        else -> return captions
    }
    return next.takeLast(LIVE_CAPTIONS)
}

internal fun liveError(code: String?): String = when (code) {
    // S33: the same copy as iOS (liveVoiceMessage) for the codes both platforms share.
    "voice_not_configured" -> "Add an API key for a live voice provider in Companion settings."
    "voice_key_rejected" -> "The provider rejected the API key saved on your desktop. Replace it in Companion settings."
    "voice_provider_unavailable" -> "The live voice provider is unavailable right now. Try again shortly."
    "unsupported", "unknown_method", "rejected", "method_not_found" -> "Update verde on the computer to use live voice."
    "offline", "unavailable" -> "Connect to the host first."
    "insufficient_scope", "scope_denied" -> "This phone isn't allowed to start live voice on this host."
    "microphone" -> "Couldn't open the microphone."
    "protocol" -> "This voice provider isn't supported yet."
    "dropped" -> "The live connection dropped."
    null -> "Live voice stopped."
    else -> "The voice provider ended the conversation."
}

/** Reads the voice selector of the active host's core. */
internal fun decodeVoice(value: JsonElement?): VoiceView? = value?.let {
    try { CoreJson.decodeFromJsonElement<VoiceQuery>(it).data } catch (_: Exception) { null }
}

private sealed interface Signal {
    data object Open : Signal
    class Text(val text: String) : Signal
    /** [refused]: by the server, not the network. */
    data class Closed(val code: String, val refused: Boolean = false) : Signal
    data object Stop : Signal
    data object Silence : Signal
}

private enum class Ending { Stopped, Reconnect, Failed }

/** The xAI conversation a call's reconnects resume (`conversation.created`). Never logged. */
private class LiveResume { var conversationId: String? = null }

internal class LiveVoice(
    private val context: Context,
    private val hosts: HostsModel,
    private val browse: StateFlow<BrowseState>,
    private val companion: CompanionModel,
) : ViewModel() {
    private val mutableUi = MutableStateFlow(LiveUi())
    val ui = mutableUi.asStateFlow()
    private val mutableInput = MutableStateFlow(0f)
    val inputLevel = mutableInput.asStateFlow()
    private val mutableOutput = MutableStateFlow(0f)
    val outputLevel = mutableOutput.asStateFlow()
    private val mutableVoice = MutableStateFlow<VoiceView?>(null)
    /** The host's `voice` view: providers, configured keys (never the keys) and the latest session. */
    val voice = mutableVoice.asStateFlow()

    /** The companion chat's model (set by the shell); `ask_companion` sends through it. */
    var companionTranscript: TranscriptModel? = null
    /** The current companion snapshot and workspace labels (set by the shell) for the tools. */
    var snapshot: () -> CompanionSnapshot? = { null }
    var workspaceLabel: (String) -> String? = { null }

    private val client by lazy { OkHttpClient.Builder().pingInterval(20, TimeUnit.SECONDS).build() }
    /**
     * Audio setup and teardown (communication mode, focus, routing, AudioTrack/AudioRecord, thread
     * joins) are blocking binder calls that took the main thread for hundreds of ms around a call's
     * start and end. They run on this lane instead, one at a time and in order.
     */
    private val route by lazy { LiveAudioRoute(context) }
    @OptIn(ExperimentalCoroutinesApi::class)
    private val audio = LiveAudioLane(Dispatchers.IO.limitedParallelism(1), acquire = { route.acquire() }, release = { route.release() })
    private var job: Job? = null
    private var activeCallToken: Long? = null
    private val replyJobs = mutableListOf<Job>()
    private val handoffCalls = LiveHandoffCalls()
    private val responseGate = LiveResponseGate()
    /** The request the voice last read out. A yes counts only for that one. */
    private val reading = ApprovalReading()
    /** Milliseconds of a clock that never jumps. */
    private fun steady() = System.nanoTime() / 1_000_000
    private val acceptedRequests = MutableStateFlow<Set<String>>(emptySet())
    private var replyRevision = 0L
    private var latestRequestId: String? = null
    private val supersededRequests = mutableSetOf<String>()
    private val hangUp: () -> Unit = { stop() }
    private var signals: Channel<Signal>? = null
    private var socket: WebSocket? = null
    private var protocol: LiveProtocol? = null
    private var mic: LiveMic? = null
    @Volatile private var lastActivity = 0L
    private var transcript: LiveTranscript? = null
    /** The companion a call is with; its text never goes to another one. A null id means the active one. */
    private data class CallTarget(val hostId: String?, val companionId: String?)
    /** Ended sessions with lines not yet stored (no conversation yet, refused, offline); retried until they are. */
    private val unsaved = ArrayList<Pair<LiveTranscript, CallTarget>>()
    private var saver: Job? = null
    private val saveLock = kotlinx.coroutines.sync.Mutex()

    init {
        // The ongoing-call notification's Hang up, or verde swiped away from Recents.
        LiveCalls.hangUp = hangUp
        viewModelScope.launch {
            browse.map { it.hostId }.distinctUntilChanged().collectLatest { id ->
                stop()
                mutableVoice.value = null
                if (id == null) return@collectLatest
                val host = try { hosts.core(id) } catch (e: CancellationException) { throw e } catch (_: Exception) { null } ?: return@collectLatest
                mutableVoice.value = decodeVoice(try { host.query("voice") } catch (e: CancellationException) { throw e } catch (_: Exception) { null })
                host.views.map { it["voice"] }.filterNotNull().distinctUntilChanged().collect { value ->
                    decodeVoice(value)?.let { mutableVoice.value = it }
                }
            }
        }
    }

    private suspend fun core(): CoreHost? = try { hosts.activeCore() } catch (e: CancellationException) { throw e } catch (_: Exception) { null }

    private suspend fun dispatch(intentId: String = UUID.randomUUID().toString(), build: (Long, Long, String) -> Event): Pair<CoreHost, String>? {
        val host = core() ?: return null
        val id = intentId
        return try { host.send { n, w -> build(n, w, id) }; host to id }
        catch (e: CancellationException) { throw e } catch (_: Exception) { null }
    }

    fun refreshProviders() {
        viewModelScope.launch { dispatch { n, w, id -> EventVoiceProvidersRefresh(now_ms = n, wall_time_ms = w, intent_id = id) } }
    }

    /**
     * Saves provider settings on the desktop. [apiKey]: null keeps the stored key, "" removes it.
     * [onDone] gets null on success, else a message. The key is never kept on this phone.
     */
    fun configure(provider: String, apiKey: String?, model: String?, voiceName: String?, makeDefault: Boolean?, onDone: (String?) -> Unit) {
        viewModelScope.launch {
            val sent = dispatch { n, w, id -> EventVoiceProviderConfigure(now_ms = n, wall_time_ms = w, intent_id = id, provider = provider,
                api_key = apiKey, model = model, voice = voiceName, make_default = makeDefault) }
            if (sent == null) { onDone("Couldn't reach the host."); return@launch }
            val op = withTimeoutOrNull(30_000) { awaitOperation(sent.first, sent.second) }
            onDone(when {
                op == null -> "The host didn't answer."
                op.state == "succeeded" -> null
                else -> op.error?.code?.let { if (it == "invalid_params") "The desktop rejected these settings." else liveError(it) } ?: "Couldn't save."
            })
        }
    }

    private var activeCompanionId: String? = null
    private var statusHostId: String? = null
    private var statusTarget: VoiceSessionCompanion? = null

    fun toggle(companionId: String? = null) = if (ui.value.active) stop() else start(companionId)

    fun start(companionId: String? = null) {
        if (ui.value.active) return
        activeCompanionId = companionId ?: companion.state.value.active?.id
        statusHostId = browse.value.hostId
        statusTarget = null
        // A new call also retires relays after a natural disconnect or failure.
        replyRevision++
        replyJobs.forEach { it.cancel() }; replyJobs.clear()
        latestRequestId = null; supersededRequests.clear()
        handoffCalls.clear(); acceptedRequests.value = emptySet()
        mutableUi.value = LiveUi(phase = LivePhase.Connecting)
        connectingSince = System.currentTimeMillis()
        val entry = activeCompanionId?.let { target -> companion.state.value.companions?.firstOrNull { it.id == target } }
            ?: companion.state.value.active
        val name = entry?.name.orEmpty()
        val record = LiveTranscript(assistantAuthor = liveAssistantAuthor(name))
        transcript = record
        val target = CallTarget(statusHostId, activeCompanionId)
        val started = System.currentTimeMillis()
        // Like a phone call: keeps going while verde is in the background, with a notification to return to it.
        val call = LiveCalls.started(context, name)
        activeCallToken = call
        job = viewModelScope.launch {
            // Long sessions save as they go; every ending (End, background, silence, error) saves the rest.
            val ticker = launch { while (isActive) { delay(LIVE_SAVE_INTERVAL_MS); saveActive(target) } }
            // Communication mode and routing come up while the desktop mints the session, not after.
            audio.hold(this)
            try { converseLoop(record, started) } finally {
                ticker.cancel()
                endCall(call)
                // Before anything that suspends: End cancels this job, and whatever follows a suspension is skipped.
                finishTranscript(record, target)
                audio.drop()
            }
        }
    }

    private suspend fun converseLoop(record: LiveTranscript, started: Long) {
        run {
            var attempts = 0
            // xAI conversation to resume after a drop; never logged.
            val resume = LiveResume()
            while (currentCoroutineContext().isActive) {
                val session = createSession() ?: return
                // Timings only (no ids, tokens or audio): where a slow start spends its time.
                Log.i(TAG, "live session ready in ${System.currentTimeMillis() - started} ms")
                val proto = liveProtocol(session) ?: return fail("protocol")
                mutableUi.update { it.copy(provider = session.provider, voice = session.voice) }
                val now = System.currentTimeMillis()
                record.header("\uD83C\uDF99 Live voice \u00b7 ${providerLabel(session.provider)} \u00b7 " +
                    java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT).format(java.util.Date(now)), now)
                when (converse(session, proto, started, resume)) {
                    Ending.Stopped -> { mutableUi.value = LiveUi(); return }
                    Ending.Failed -> return
                    Ending.Reconnect -> {
                        if (++attempts > MAX_RECONNECTS) return fail("dropped")
                        mutableUi.update { it.copy(phase = LivePhase.Reconnecting) }
                        delay(500L * attempts)
                    }
                }
            }
        }
    }

    // ---- Saving the conversation as text ----


    /** The thread [target]'s transcripts are saved to; null while it has none or another host is selected. */
    private fun saveTarget(target: CallTarget): Pair<String, String>? {
        val state = companion.state.value
        if (target.hostId == null || browse.value.hostId != target.hostId || state.hostId != target.hostId) return null
        val entry = if (target.companionId == null) state.active else state.companions?.firstOrNull { it.id == target.companionId }
        return entry?.takeIf { it.thread_id.isNotEmpty() && it.workspace_id.isNotEmpty() }?.let { it.workspace_id to it.thread_id }
    }

    /** A companion turn is streaming in that thread: periodic saves wait so lines don't land mid-reply. */
    private fun companionTurnRunning(target: Pair<String, String>): Boolean {
        val visible = companionTranscript
        if (matchingTranscriptTurnId(
                visible?.workspaceId,
                visible?.threadId,
                visible?.state?.value?.turn?.turn_id,
                target.first,
                target.second,
            ) != null
        ) return true
        val thread = browse.value.workspaces?.items?.find { it.workspace_id == target.first }?.threads?.find { it.thread_id == target.second }
        return thread != null && activeTurn(thread.status)
    }

    private suspend fun saveActive(call: CallTarget) {
        val record = transcript ?: return
        val target = saveTarget(call) ?: return
        if (companionTurnRunning(target)) return
        saveLock.withLockSafe { save(record, target, final = false) }
    }

    private fun finishTranscript(record: LiveTranscript, target: CallTarget) {
        if (transcript === record) transcript = null
        if (record.pending(final = true).isEmpty()) return
        unsaved += record to target
        if (saver?.isActive == true) return
        // Lines keep their keys, so a save whose answer was lost doesn't store them twice.
        saver = viewModelScope.launch {
            var pause = SAVE_RETRY_MS
            while (true) {
                flushUnsaved()
                if (unsaved.isEmpty()) break
                val before = saveState()
                // Sooner when the host comes back or the companion gets its conversation.
                val changed = withTimeoutOrNull(pause) { combine(browse, companion.state) { _, _ -> saveState() }.first { it != before } }
                pause = if (changed != null) SAVE_RETRY_MS else minOf(pause * 2, MAX_SAVE_RETRY_MS)
            }
        }
    }

    /** What decides whether waiting transcripts can be saved. */
    private fun saveState() = browse.value.let { it.host?.phase == "ready" && it.networkAvailable } to unsaved.map { saveTarget(it.second) }

    /** Saves every ended session's remaining lines; anything that fails stays queued for the next try. */
    private suspend fun flushUnsaved() = saveLock.withLock {
        for (item in unsaved.toList()) {
            val target = saveTarget(item.second) ?: continue
            if (save(item.first, target, final = true)) unsaved.remove(item)
        }
    }

    /** Sends the record's pending lines in batches; true when nothing is left to save. */
    private suspend fun save(record: LiveTranscript, target: Pair<String, String>, final: Boolean): Boolean {
        for (batch in saveBatches(record.pending(final))) {
            val messages = transcriptMessages(batch)
            if (messages.isEmpty()) { record.markSaved(batch.size); continue }
            val sent = dispatch { n, w, id -> EventCompanionTranscriptSave(now_ms = n, wall_time_ms = w, intent_id = id,
                workspace_id = target.first, thread_id = target.second, session_id = record.sessionId, messages = messages) } ?: return false
            val op = withTimeoutOrNull(SAVE_WAIT_MS) { awaitOperation(sent.first, sent.second) }
            if (op?.state != "succeeded") return false
            record.markSaved(batch.size)
        }
        return record.pending(final).isEmpty()
    }

    private suspend inline fun <T> kotlinx.coroutines.sync.Mutex.withLockSafe(block: () -> T): T? =
        if (tryLock()) try { block() } finally { unlock() } else null

    private fun endCall(token: Long? = activeCallToken) {
        val target = token ?: return
        if (activeCallToken == target) activeCallToken = null
        LiveCalls.ended(context, target)
    }

    /** Ends Live now; cancelling the conversation releases the socket, mic, speaker, notification and audio route. */
    fun stop() {
        replyRevision++
        latestRequestId = null; supersededRequests.clear()
        replyJobs.forEach { it.cancel() }; replyJobs.clear()
        mic?.cancel()
        signals?.trySend(Signal.Stop)
        job?.cancel()
        job = null
        endCall()
        mutableUi.value = LiveUi()
        mutableInput.value = 0f
        mutableOutput.value = 0f
    }

    fun toggleMute() {
        val muted = !ui.value.muted
        mic?.muted = muted
        mutableUi.update { it.copy(muted = muted) }
    }

    fun dismissError() { if (ui.value.phase == LivePhase.Failed) mutableUi.value = LiveUi() }

    /**
     * A8-4: one state at a time. A start that fails at once (no key, offline) still shows
     * "Connecting…" briefly on its own, then the failure replaces it; never both together.
     */
    private suspend fun fail(code: String?) {
        if (ui.value.phase == LivePhase.Connecting) {
            val shown = System.currentTimeMillis() - connectingSince
            if (shown < MIN_CONNECTING_MS) delay(MIN_CONNECTING_MS - shown)
        }
        mutableUi.update { it.copy(phase = LivePhase.Failed, error = liveError(code), errorCode = code) }
    }
    private var connectingSince = 0L

    private suspend fun createSession(): VoiceSession? {
        val sent = dispatch { n, w, id -> EventVoiceSessionCreate(now_ms = n, wall_time_ms = w, intent_id = id,
            companion_id = activeCompanionId ?: companion.state.value.active?.id) } ?: run { fail("offline"); return null }
        val (host, id) = sent
        val session = withTimeoutOrNull(SESSION_WAIT_MS) {
            host.views.map { decodeVoice(it["voice"])?.session }.first { it != null && it.intent_id == id && it.status != "pending" }
        }
        if (session == null) { fail("voice_provider_unavailable"); return null }
        if (session.status != "ready") { fail(session.error_code); return null }
        if (statusTarget == null) statusTarget = session.companion
        return session
    }

    /** One WebSocket conversation; returns how it ended. */
    private suspend fun converse(session: VoiceSession, proto: LiveProtocol, started: Long, resume: LiveResume): Ending {
        responseGate.reset()
        // A new conversation knows nothing of an earlier reading.
        reading.clear()
        val channel = Channel<Signal>(Channel.UNLIMITED)
        val answeredCalls = mutableSetOf<String>()
        signals = channel
        protocol = proto
        val speaker = LiveSpeaker(proto.outputRate) { mutableOutput.value = it }
        // A reconnect resumes the xAI conversation, so the model keeps its context.
        val resumeId = resume.conversationId?.takeIf { session.protocol == "openai_realtime" && session.provider != "openai" }
        val url = resumeId?.let { resumeUrl(session.websocket_url, it) } ?: session.websocket_url
        // Until the provider confirms the session, a refusal means the conversation can't be resumed.
        var resuming = resumeId != null
        val request = Request.Builder().url(url).apply {
            if (session.auth == "bearer") header("Authorization", "Bearer ${session.token}")
        }.build()
        val ws = client.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) { channel.trySend(Signal.Open) }
            override fun onMessage(webSocket: WebSocket, text: String) { channel.trySend(Signal.Text(text)) }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) { channel.trySend(Signal.Text(bytes.utf8())) }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { webSocket.close(1000, null); channel.trySend(Signal.Closed("closed", refused = true)) }
            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { channel.trySend(Signal.Closed("closed", refused = true)) }
            // Exceptions may carry the URL (and so a query token): never log them.
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                channel.trySend(Signal.Closed(if (response?.code == 401 || response?.code == 403) "voice_key_rejected" else "dropped", refused = response != null))
            }
        })
        socket = ws
        lastActivity = System.currentTimeMillis()
        val silence = viewModelScope.launch {
            while (isActive) {
                delay(1_000)
                val now = System.currentTimeMillis()
                // A pause ends the user's utterance even if the provider never sends a final transcript.
                transcript?.let { record -> record.tick(now); mutableUi.update { it.copy(captions = record.captions()) } }
                if (now - lastActivity > LIVE_SILENCE_MS) channel.trySend(Signal.Silence)
            }
        }
        var ready = false
        var capture: LiveMic? = null
        fun goLive() {
            if (ready) return
            ready = true
            mutableUi.update { it.copy(phase = LivePhase.Live, error = null) }
            Log.i(TAG, "live in ${System.currentTimeMillis() - started} ms")
            val created = LiveMic(proto.inputRate) { chunk, level ->
                mutableInput.value = level
                if (level > SPEECH_LEVEL) lastActivity = System.currentTimeMillis()
                ws.send(proto.audio(chunk))
            }
            created.muted = ui.value.muted
            capture = created
            mic = created
            audio.launch(viewModelScope) {
                if (socket !== ws) { created.stop(); return@launch }
                if (!created.start() && socket === ws) channel.trySend(Signal.Closed("microphone"))
            }
        }
        try {
            // The socket connects meanwhile; Open waits in the channel.
            audio.run { speaker.start() }
            for (signal in channel) when (signal) {
                Signal.Open -> {
                    proto.setup(session).forEach { ws.send(it) }
                    if (proto.readyOnOpen) goLive()
                }
                is Signal.Text -> for (event in proto.parse(signal.text)) when (event) {
                    LiveEvent.Ready -> goLive()
                    is LiveEvent.Configured -> {
                        resuming = false
                        if (session.voice.isNotEmpty() && !event.voice.equals(session.voice, ignoreCase = true))
                            Log.w(TAG, "the provider doesn't know the chosen voice and is using its default")
                        goLive()
                    }
                    is LiveEvent.Audio -> { responseGate.started(); speaker.play(event.pcm); reading.audio(event.pcm.size, proto.outputRate, steady()); lastActivity = System.currentTimeMillis() }
                    // Transcript events: merged per utterance/response in the record; captions show the same lines.
                    is LiveEvent.AssistantText -> { responseGate.started(); reading.said(event.delta); transcribe(event) }
                    LiveEvent.ResponseStarted -> { responseGate.started(); reading.began(); transcribe(event) }
                    LiveEvent.TurnDone -> { responseGate.finished(); reading.ended(); askToGoOn(ws); transcribe(event) }
                    is LiveEvent.UserText, is LiveEvent.UserPartial -> {
                        val words = if (event is LiveEvent.UserText) event.text else (event as LiveEvent.UserPartial).text
                        if (words.isNotEmpty()) reading.userSpoke(steady())
                        lastActivity = System.currentTimeMillis()
                        transcribe(event)
                    }
                    LiveEvent.Interrupted -> {
                        speaker.flush()
                        reading.interrupted(steady())
                        lastActivity = System.currentTimeMillis()
                        transcribe(event)
                    }
                    is LiveEvent.ToolCall -> {
                        responseGate.called()
                        viewModelScope.launch {
                            // A new connection reset the gate; this call isn't one of its own.
                            if (socket !== ws) return@launch
                            if (event.callId.isNotEmpty() && event.callId in answeredCalls) { responseGate.dropped(); askToGoOn(ws); return@launch }
                            val output = try { if (event.name == "ask_companion") handoffCalls.result(viewModelScope, event.callId) { runTool(event.name, event.arguments) } else runTool(event.name, event.arguments) } catch (e: CancellationException) { if (socket === ws) responseGate.dropped(); throw e }
                                catch (_: Exception) { buildJsonObject { put("error", "failed") } }
                            if (socket !== ws) return@launch
                            val repeated = event.callId.isNotEmpty() && event.callId in answeredCalls
                            // The first message is the result; the rest ask the model to go on.
                            val messages = proto.toolResult(event.callId, event.name, output)
                            if (!repeated && messages.take(1).all { ws.send(it) }) {
                                if (event.callId.isNotEmpty()) answeredCalls += event.callId
                                responseGate.answered(messages.drop(1))
                                if (output["accepted"]?.jsonPrimitive?.booleanOrNull == true) {
                                    output["request_id"]?.jsonPrimitive?.contentOrNull?.let { acceptedRequests.value += it }
                                }
                            } else responseGate.dropped()
                            askToGoOn(ws)
                        }
                    }
                    LiveEvent.GoAway -> return Ending.Reconnect
                    is LiveEvent.Conversation -> resume.conversationId = event.id
                    is LiveEvent.Failure -> if (resuming) { resume.conversationId = null; return Ending.Reconnect } else { fail(event.code); return Ending.Failed }
                    is LiveEvent.Ignored -> Log.d(TAG, "ignored live event type ${event.type.take(64)}")
                }
                Signal.Stop, Signal.Silence -> return Ending.Stopped
                is Signal.Closed -> {
                    when (liveDrop(signal.code, signal.refused, ready, resuming, resumable = resume.conversationId != null)) {
                        LiveDrop.Reconnect -> return Ending.Reconnect
                        LiveDrop.Fresh -> { resume.conversationId = null; return Ending.Reconnect }
                        LiveDrop.Fail -> { fail(signal.code); return Ending.Failed }
                    }
                }
            }
            return Ending.Stopped
        } finally {
            silence.cancel()
            // Only this conversation's own: after End then Start, the next call may already have set them.
            if (signals === channel) signals = null
            if (socket === ws) socket = null
            if (protocol === proto) protocol = null
            if (mic === capture) mic = null
            ws.close(1000, null)
            channel.close()
            audio.runAlways { capture?.stop(); speaker.stop() }
            // Unless a newer call is already up by now.
            if (socket == null) { mutableInput.value = 0f; mutableOutput.value = 0f }
        }
    }

    /** Asks the model to go on after its tool calls, if that is due. */
    private fun askToGoOn(ws: WebSocket) {
        val ask = responseGate.takeAsk()
        if (ask.isNotEmpty() && !ask.all { ws.send(it) }) responseGate.cancelRequested()
    }

    private fun transcribe(event: LiveEvent) {
        val record = transcript
        if (record == null) { mutableUi.update { it.copy(captions = liveCaptions(it.captions, event)) }; return }
        record.feed(event, System.currentTimeMillis())
        mutableUi.update { it.copy(captions = record.captions()) }
    }

    /** Sends a text update into the live conversation (e.g. the companion's finished reply). */
    private fun inject(text: String): Boolean {
        val ws = socket ?: return false
        val proto = protocol ?: return false
        responseGate.requested()
        val sent = proto.inject(text).map { ws.send(it) }.all { it }
        if (!sent) responseGate.cancelRequested()
        return sent
    }

    private suspend fun currentStatus(): JsonObject {
        val state = browse.value
        val hostId = state.hostId ?: return buildJsonObject { put("error", "not_ready") }
        val entry = resolveLiveCompanion(companion.state.value.companions, companion.state.value.active, activeCompanionId)
            ?: return buildJsonObject { put("error", "not_ready") }
        if (statusHostId != null && statusHostId != hostId || statusTarget?.let {
            it.id != entry.id || it.workspace_id != entry.workspace_id || it.thread_id != entry.thread_id
        } == true) return buildJsonObject { put("error", "scope_changed") }
        return liveStatusTool(hostId, entry.id, entry.workspace_id, entry.thread_id,
            readCrew = {
                check(state.host?.phase == "ready" && state.networkAvailable && state.savedAtMs == null)
                val id = UUID.randomUUID().toString()
                withTimeout(20_000) {
                    val host = hosts.core(hostId) ?: error("offline")
                    host.send { n, w -> EventCompanionCrewRefresh(now_ms = n, wall_time_ms = w,
                        intent_id = id, workspace_id = entry.workspace_id, thread_id = entry.thread_id, fresh = true) }
                    check(awaitOperation(host, id).state == "succeeded")
                    // A UI refresh may already be in flight: its coalesced receipt isn't the data.
                    val crew = host.views.mapNotNull { views ->
                        views[COMPANION_SELECTOR]?.let { CoreJson.decodeFromJsonElement<CompanionQuery>(it).data?.crew }
                            ?.takeIf { !it.loading }
                    }.first()
                    check(crew.loaded && crew.error == null && crew.workspace_id == entry.workspace_id && crew.thread_id == entry.thread_id)
                    crew.links
                }
            },
            stillCurrent = { browse.value.hostId == hostId && companion.state.value.companions?.any {
                it.id == entry.id && it.workspace_id == entry.workspace_id && it.thread_id == entry.thread_id
            } == true },
            needs = { browse.value.home?.items.orEmpty().filter { it.needs_you } }, workspaceLabel = workspaceLabel)
    }

    private suspend fun runTool(name: String, arguments: JsonObject): JsonObject = when (name) {
        "ask_companion" -> ask((arguments["request"] as? JsonPrimitive)?.contentOrNull.orEmpty(), (arguments["supersedes_previous"] as? JsonPrimitive)?.booleanOrNull == true,
            (arguments["supersedes_request_id"] as? JsonPrimitive)?.contentOrNull)
        "stop_companion" -> stopCompanion()
        "companion_status" -> currentStatus()
        "decide_approval" -> decide((arguments["chat"] as? JsonPrimitive)?.contentOrNull.orEmpty(),
            (arguments["approve"] as? JsonPrimitive)?.booleanOrNull)
        else -> buildJsonObject { put("error", "unknown_tool") }
    }

    /** Hands [request] to the companion as a spoken turn and reports its reply into the conversation when done. */
    private suspend fun ask(request: String, supersedes: Boolean, supersedesId: String?): JsonObject {
        if (request.isBlank()) return buildJsonObject { put("accepted", false); put("error", "empty_request") }
        val target = resolveLiveCompanion(companion.state.value.companions, companion.state.value.active, activeCompanionId)
            ?: return buildJsonObject { put("accepted", false); put("error", "companion_not_ready") }
        if (target.thread_id.isEmpty()) return buildJsonObject { put("accepted", false); put("error", "companion_not_ready") }
        if (supersedes) (supersedesId ?: latestRequestId)?.let { supersededRequests.add(it) }
        val revision = replyRevision
        val spoken = ui.value.captions.lastOrNull { it.user }?.text.orEmpty()
        val prompt = request.trim() + if (spoken.isBlank()) "" else "\n\nLatest voice transcript (may contain transcription errors; the corrected request above takes precedence):\n$spoken"
        // Assign identity before any suspension so concurrent requests cannot
        // reverse which one a later correction supersedes.
        val id = UUID.randomUUID().toString()
        latestRequestId = id
        val sent = dispatch(id) { n, w, intent -> EventVoiceRequestSubmit(now_ms=n, wall_time_ms=w, intent_id=intent,
            workspace_id=target.workspace_id, thread_id=target.thread_id, prompt=prompt) }
            ?: return buildJsonObject { put("accepted", false); put("error", "offline") }
        val host = sent.first
        val op = withTimeoutOrNull(APPROVAL_WAIT_MS) { awaitOperation(host, id) }
        if (op?.state != "succeeded") return buildJsonObject {
            if (op == null || op.state == "uncertain") put("accepted", JsonNull) else put("accepted", false)
            put("request_id", id); put("error", op?.error?.code ?: "delivery_uncertain")
            put("guidance", "Delivery is not confirmed. Check this request before retrying.")
        }
        val accepted = decodeVoice(host.query("voice"))?.requests?.find { it.intent_id == id }
            ?: return buildJsonObject { put("accepted", JsonNull); put("request_id", id); put("error", "delivery_uncertain") }
        if (revision != replyRevision) return buildJsonObject {
            put("accepted", true); put("request_id", id); put("turn_id", accepted.turn_id)
        }
        transcript?.system("→ Asked ${target.name}: ${request.trim()}", System.currentTimeMillis())
        replyJobs.removeAll { it.isCompleted }
        replyJobs += viewModelScope.launch {
            val finished = withTimeoutOrNull(ASK_WAIT_MS) {
                host.views.mapNotNull { decodeVoice(it["voice"])?.requests?.find { r -> r.intent_id == id && r.turn_id == accepted.turn_id } }
                    .first { it.status in setOf("completed", "failed", "aborted", "interrupted", "uncertain") }
            } ?: return@launch
            // Publish acceptance before findings, even if the companion finishes immediately.
            withTimeoutOrNull(ASK_WAIT_MS) { acceptedRequests.first { id in it } } ?: return@launch
            val body = finished.reply.ifBlank { if (finished.error_code == "reply_unavailable") "The reply could not be recovered. Do not repeat this task automatically." else "Request ended with status ${finished.status}." }
            val update = "Request $id, turn ${finished.turn_id}, task: ${request.take(2000)}\n" + companionUpdate(body)
            withTimeoutOrNull(ASK_WAIT_MS) {
                while (revision == replyRevision && id !in supersededRequests) {
                    val ready = ui.first { it.phase != LivePhase.Reconnecting && it.phase != LivePhase.Connecting }
                    if (ready.phase != LivePhase.Live) return@withTimeoutOrNull
                    responseGate.idle.first { it }
                    if (revision != replyRevision || id in supersededRequests) return@withTimeoutOrNull
                    if (ui.value.phase != LivePhase.Live || !responseGate.idle.value) continue
                    if (inject(update)) {
                        transcript?.system("← ${target.name} replied", System.currentTimeMillis())
                        return@withTimeoutOrNull
                    }
                    delay(250)
                }
            }
        }
        return buildJsonObject { put("accepted", true); put("request_id", id); put("turn_id", accepted.turn_id); put("status", accepted.status) }
    }

    private suspend fun stopCompanion(): JsonObject {
        val revision = replyRevision
        val target = resolveLiveCompanion(companion.state.value.companions, companion.state.value.active, activeCompanionId)
            ?: return buildJsonObject { put("stopped", false); put("error", "companion_not_ready") }
        val host = core() ?: return buildJsonObject { put("stopped", false); put("error", "offline") }
        val visible = companionTranscript
        val ids = stopCompanionTurnIds(
            requests = decodeVoice(host.query("voice"))?.requests.orEmpty(),
            target = target,
            transcriptWorkspaceId = visible?.workspaceId,
            transcriptThreadId = visible?.threadId,
            transcriptTurnId = visible?.state?.value?.turn?.turn_id,
        )
        if (revision != replyRevision) return buildJsonObject { put("stopped", false); put("error", "call_ended") }
        if (ids.isEmpty()) return buildJsonObject { put("stopped", false); put("error", "not_running") }
        replyRevision++; replyJobs.forEach { it.cancel() }; replyJobs.clear()
        val unconfirmed = mutableListOf<String>()
        for (turn in ids) {
            val sent = dispatch { n, w, id -> EventVoiceRequestCancel(now_ms=n, wall_time_ms=w, intent_id=id, turn_id=turn) }
            if (sent == null) { unconfirmed.add(turn); continue }
            val op = withTimeoutOrNull(APPROVAL_WAIT_MS) { awaitOperation(sent.first, sent.second) }
            if (op?.state != "succeeded") unconfirmed.add(turn)
        }
        return buildJsonObject {
            if (unconfirmed.isEmpty()) put("stopped", true) else {
                put("stopped", JsonNull); put("error", "delivery_uncertain")
                put("unconfirmed_turns", JsonArray(unconfirmed.map { JsonPrimitive(it) }))
            }
        }
    }

    /**
     * Answers the one request the voice spoke about. A yes counts only after the whole command was
     * read out; until then it is offered to be read.
     */
    private suspend fun decide(chat: String, approve: Boolean?): JsonObject {
        fun answer(error: String, say: String? = null, next: String? = null, title: String? = null) = buildJsonObject {
            title?.let { put("chat", it) }
            put("error", error)
            say?.let { put("say", it) }
            next?.let { put("next", it) }
        }
        if (approve == null) return answer("missing_decision")
        val current = snapshot() ?: return answer("not_ready")
        val target = when (val match = matchApproval(chat, approvalCandidates(current.needs, current.crew))) {
            ApprovalMatch.NotFound -> {
                if (reading.request == null) return answer("not_found")
                reading.clear()
                return answer("request_gone", APPROVAL_GONE)
            }
            ApprovalMatch.Ambiguous -> return answer("ambiguous")
            is ApprovalMatch.Found -> match.candidate
        }
        val place = target.workspaceId + "\u0000" + target.threadId
        val heard = reading.answer(steady())
        val spoken = reading.request.takeIf { reading.chat == place }
        val call = socket
        val host = core() ?: return answer("offline")
        try {
            host.send { n, w -> EventThreadOpen(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(),
                workspace_id = target.workspaceId, thread_id = target.threadId) }
        } catch (e: CancellationException) { throw e } catch (_: Exception) { return answer("offline") }
        val selector = chatSelector("thread", target.workspaceId, target.threadId)
        val open = host.awaitView(selector, APPROVAL_WAIT_MS) { value ->
            CoreJson.decodeFromJsonElement<ThreadQuery>(value).data?.takeIf { !it.stale }?.approval?.takeIf { it.resolution != "pending" }
        }
        if (socket !== call) return answer("no_pending_approval")
        if (open == null) {
            val loaded = host.awaitView(selector, 1_000) { value -> CoreJson.decodeFromJsonElement<ThreadQuery>(value).data?.takeIf { !it.stale } }
            if (spoken == null || loaded == null) return answer("no_pending_approval")
            reading.clear()
            return answer("request_gone", APPROVAL_GONE, title = target.title)
        }
        val offer = approvalOffer(open.request)
        if (spoken != null && spoken != open.key) {
            reading.offer(place, open.key, offer.required)
            return answer("request_gone", "$APPROVAL_GONE There is a new one.\n${offer.say}", ASK_AGAIN, target.title)
        }
        if (approve) when (if (spoken == null) ApprovalReading.Answer.Unread else heard) {
            ApprovalReading.Answer.Counts -> {}
            ApprovalReading.Answer.Wait -> return answer("wait_for_the_answer", title = target.title)
            ApprovalReading.Answer.Unread, ApprovalReading.Answer.Never -> {
                reading.offer(place, open.key, offer.required)
                val never = reading.answer(steady()) == ApprovalReading.Answer.Never
                val say = if (never && offer.required != null) "I could not read this request out in full. Open the chat to approve it. I can deny it for you." else offer.say
                return answer(if (never) "approve_in_the_chat" else "read_it_out_first", say, ASK_AGAIN, target.title)
            }
        }
        val decision = if (approve) ApprovalDecision.Approve else ApprovalDecision.Deny
        val sent = decideApproval(host, ApprovalTarget.of(target.workspaceId, target.threadId, open), decision) as? DecideResult.Sent
        val op = sent?.let { withTimeoutOrNull(APPROVAL_WAIT_MS) { awaitOperation(host, it.intentId) } }
        if (op?.state != "succeeded") {
            if (!staleApprovalError(op?.error)) return answer("failed", ApprovalOutcome.Unconfirmed.text, title = target.title)
            reading.clear()
            return answer("request_gone", APPROVAL_GONE, title = target.title)
        }
        reading.clear()
        transcript?.system((if (approve) "\u2713 Approved " else "\u2717 Denied ") + target.title, System.currentTimeMillis())
        return buildJsonObject {
            put("chat", target.title); put("ok", true); put("decision", if (approve) "approved" else "denied")
            put("say", (if (approve) "Allowed: " else "Denied: ") + (offer.command ?: target.title))
        }
    }

    // The cancelled conversation stops the mic, speaker, notification and route.
    override fun onCleared() {
        if (LiveCalls.hangUp === hangUp) LiveCalls.hangUp = {}
        stop()
    }

    companion object {
        private const val TAG = "VerdeLive"
        const val MAX_RECONNECTS = 3
        const val SESSION_WAIT_MS = 50_000L
        /** A8-4: "Connecting…" stays up at least this long before a failure replaces it. */
        const val MIN_CONNECTING_MS = 700L
        const val APPROVAL_WAIT_MS = 15_000L
        private const val ASK_AGAIN = "Say this word for word, every symbol included, then stop and wait. Call decide_approval again only with the user's answer."
        const val ASK_WAIT_MS = 30 * 60_000L
        const val SAVE_WAIT_MS = 60_000L
        const val SAVE_RETRY_MS = 5_000L
        const val MAX_SAVE_RETRY_MS = 60_000L
        /** Mic level that counts as the user talking for the silence timeout. */
        const val SPEECH_LEVEL = .08f
    }
}

/** Resolves the companion targeted by a live voice call without silently redirecting to a later UI selection. */
internal fun resolveLiveCompanion(
    companions: List<CompanionEntry>?,
    active: CompanionEntry?,
    activeCompanionId: String?,
): CompanionEntry? =
    if (activeCompanionId != null) companions?.firstOrNull { it.id == activeCompanionId }
    else active

/** Returns the visible transcript's running turn id only when that transcript belongs to [workspaceId]/[threadId]. */
internal fun matchingTranscriptTurnId(
    transcriptWorkspaceId: String?,
    transcriptThreadId: String?,
    transcriptTurnId: String?,
    workspaceId: String,
    threadId: String,
): String? =
    transcriptTurnId?.takeIf { transcriptWorkspaceId == workspaceId && transcriptThreadId == threadId }

/** Collects turn ids to cancel for `stop_companion`, ignoring requests and visible transcripts for other companions. */
internal fun stopCompanionTurnIds(
    requests: List<VoiceRequest>,
    target: CompanionEntry,
    transcriptWorkspaceId: String?,
    transcriptThreadId: String?,
    transcriptTurnId: String?,
): List<String> {
    val pending = requests.filter {
        it.workspace_id == target.workspace_id && it.thread_id == target.thread_id &&
            it.status in setOf("sending", "queued", "running", "waiting_approval", "uncertain")
    }.map { it.turn_id }
    val visible = matchingTranscriptTurnId(
        transcriptWorkspaceId,
        transcriptThreadId,
        transcriptTurnId,
        target.workspace_id,
        target.thread_id,
    )
    return (pending + listOfNotNull(visible)).distinct()
}
