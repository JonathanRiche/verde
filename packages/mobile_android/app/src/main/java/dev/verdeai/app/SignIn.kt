package dev.verdeai.app

import android.net.Uri
import androidx.lifecycle.ViewModel
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.UUID

/*
 * Browser sign-in (docs/web-sign-in.md): a browser asks to be let in to a computer, and a person
 * allows or denies it here. Each host's core reads, refreshes and expires the requests; this file
 * only decides which one is on screen. Nothing but a tap on Allow or Deny calls [SignInModel.answer]:
 * a link, a scanned code, a notification or an arriving request can only show the sheet.
 * Codes, addresses and logins stay in memory and are never logged.
 */

/** What to show: a tapped or scanned link, or a request named by a notification or a list row. */
internal data class SignInOpen(val link: String? = null, val hostId: String? = null, val requestId: String? = null)

/** Routing only, so a broken sign-in link isn't taken for a pairing link; the core reads the link itself. */
internal fun isSignInLink(text: String): Boolean = Uri.parse(text).let { it.scheme == "verde" && it.host == "signin" }

/** Reads a sign-in link and finds its computer among the paired ones; null when that couldn't be done. */
internal fun interface SignInLinks {
    suspend fun resolve(request: SignInLinkRequest): SignInLink?
}

/** The core's strict rules (`signin_link`, core-api.md §9). */
internal object JniSignInLinks : SignInLinks {
    override suspend fun resolve(request: SignInLinkRequest): SignInLink? = withContext(Dispatchers.Default) {
        val body = CoreJson.encodeToJsonElement(request) as JsonObject
        val selector = CoreJson.encodeToString(JsonObject(body + ("utility" to JsonPrimitive("signin_link"))))
        CoreJson.decodeFromString<SignInLinkQuery>(JniCoreBridge.renderQuery(selector).decodeToString()).data
    }
}

internal enum class SignInPhase {
    /** Reading the request, or waiting for the connection. */
    Loading,
    /** The request is on screen; Allow and Deny work. */
    Ask,
    Allowed, Denied,
    /** Answered elsewhere, or its time is over. */
    Gone,
    /** This phone may not let browsers in. */
    Refused,
    /** The computer's Verde doesn't know browser sign-ins. */
    Outdated,
    /** The list couldn't be read. */
    Failed,
    BadLink, NotPaired;

    val final get() = this == Allowed || this == Denied || this == Gone || this == BadLink || this == NotPaired
}

/** The one sheet. It keeps the request it was opened for, whatever else arrives. */
internal data class SignInPrompt(
    val hostId: String? = null,
    val requestId: String? = null,
    /** The computer the browser signs in to. */
    val computer: String = "",
    /** It came up by itself; until someone has seen it, it may also leave by itself. */
    val auto: Boolean = false,
    val seen: Boolean = false,
    val phase: SignInPhase = SignInPhase.Loading,
    /** As it was shown: the answer sends back this code. */
    val request: SignInRequest? = null,
    val sending: Boolean = false,
    val error: String? = null,
    /** Views older than this were read before the sheet asked again; null while that is on its way. */
    val since: Long? = null,
)

/** A later read of the same session has a higher one. */
private val SignInQuery.order: Long get() = revision.toLongOrNull() ?: 0

internal data class SignInState(
    /** The latest view of each paired host, by host id. */
    val hosts: Map<String, SignInQuery> = emptyMap(),
    val prompt: SignInPrompt? = null,
    /** What went wrong with removing a browser, by host id. */
    val notices: Map<String, String> = emptyMap(),
) {
    fun view(hostId: String): SignInView? = hosts[hostId]?.data
}

/** The prompt after its host's [query]. The request on screen never changes to another one. */
internal fun signInStep(prompt: SignInPrompt, query: SignInQuery): SignInPrompt {
    val since = prompt.since
    if (prompt.phase.final || since == null || query.order < since) return prompt
    val view = query.data ?: return prompt
    val request = view.requests.find { it.request_id == prompt.requestId }
    return when {
        view.state == "unsupported" -> prompt.copy(phase = SignInPhase.Outdated, sending = false)
        view.state == "denied" -> prompt.copy(phase = SignInPhase.Refused, sending = false)
        // Never swap what is being compared: only the first copy of a request is shown and sent.
        request != null -> if (prompt.request != null) prompt.copy(phase = SignInPhase.Ask)
            else prompt.copy(phase = SignInPhase.Ask, request = request, computer = view.host.ifBlank { prompt.computer }, error = null)
        // Its own answer says how it went.
        prompt.sending -> prompt
        view.state == "ready" -> prompt.copy(phase = SignInPhase.Gone)
        // Reconnecting: what was shown stays.
        prompt.request != null -> prompt
        view.state == "failed" -> prompt.copy(phase = SignInPhase.Failed, error = view.error?.message)
        else -> prompt.copy(phase = SignInPhase.Loading)
    }
}

/** The oldest waiting request nobody was asked about yet. Only a freshly read list may prompt. */
internal fun nextSignIn(order: List<String>, hosts: Map<String, SignInQuery>, asked: Set<String>): SignInPrompt? {
    for (id in order) {
        val view = hosts[id]?.data?.takeIf { it.available && it.state == "ready" } ?: continue
        val request = view.requests.firstOrNull { signInKey(id, it.request_id) !in asked && it.request_id !in view.busy_ids } ?: continue
        return SignInPrompt(hostId = id, requestId = request.request_id, computer = view.host, auto = true,
            phase = SignInPhase.Ask, request = request, since = 0)
    }
    return null
}

internal fun signInKey(hostId: String, requestId: String) = "$hostId/$requestId"

/**
 * Requests listed on screen while Verde is in front and unlocked, as their notification tags. The
 * sheet already asked about them, so their notifications are dropped (like [VisibleThread]).
 */
internal object VisibleSignIns {
    @Volatile var tags: Set<String> = emptySet()
}

internal class SignInModel(
    private val hosts: HostsModel,
    private val links: SignInLinks = JniSignInLinks,
) : ViewModel() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutableState = MutableStateFlow(SignInState())
    val state = mutableState.asStateFlow()
    private val followers = mutableMapOf<String, Job>()
    private val versions = mutableMapOf<String, Int>()
    /** Requests that had their sheet. They stay in Browser sign-in, but don't come up again. */
    private val asked = mutableSetOf<String>()
    private var opening: Job? = null

    init {
        scope.launch {
            combine(hosts.state, hosts.sessionVersions) { value, sessions -> value to sessions }.collect { (value, sessions) ->
                if (value.loading) return@collect
                val paired = value.rows.filter { it.view?.auth_state == "paired" }.map { it.saved.id }.toSet()
                for (id in followers.keys - paired) { followers.remove(id)?.cancel(); versions.remove(id); drop(id) }
                for (id in paired) {
                    val version = sessions[id] ?: 0
                    if (id in followers && versions[id] == version) continue
                    followers.remove(id)?.cancel()
                    versions[id] = version
                    // A reopened session counts its revisions from the start.
                    mutableState.update { s -> s.copy(hosts = s.hosts - id, prompt = s.prompt?.let {
                        if (it.hostId == id && it.since != null) it.copy(since = 0) else it }) }
                    followers[id] = scope.launch { follow(id) }
                }
            }
        }
        scope.launch {
            hosts.state.map { it.signIn }.distinctUntilChanged().filterNotNull().collect { target ->
                hosts.showSignIn(null)
                open(target)
            }
        }
    }

    private suspend fun follow(id: String) {
        val core = try { hosts.core(id) } catch (e: CancellationException) { throw e } catch (_: Exception) { null } ?: return
        read(core)?.let { apply(id, it) }
        core.views.map { it["signin"] }.distinctUntilChanged().filterNotNull().collect { element ->
            val query = try { CoreJson.decodeFromJsonElement<SignInQuery>(element) } catch (_: Exception) { null }
            if (query != null) apply(id, query)
        }
    }

    private suspend fun read(core: CoreHost): SignInQuery? = try {
        CoreJson.decodeFromJsonElement<SignInQuery>(core.query("signin"))
    } catch (e: CancellationException) { throw e } catch (_: Exception) { null }

    private fun apply(id: String, query: SignInQuery) {
        mutableState.update { s ->
            val known = s.hosts[id]
            if (known != null && query.order < known.order) return@update s
            s.copy(hosts = s.hosts + (id to query),
                prompt = s.prompt?.let { if (it.hostId == id) signInStep(it, query) else it })
        }
        offer()
    }

    /** The pairing is gone, and with it what this phone knew. */
    private fun drop(id: String) {
        mutableState.update { s ->
            s.copy(hosts = s.hosts - id, notices = s.notices - id, prompt = s.prompt?.let {
                if (it.hostId == id && !it.phase.final) it.copy(phase = SignInPhase.NotPaired, sending = false) else it
            })
        }
        offer()
    }

    /** Shows the next waiting request when the sheet is free. */
    private fun offer() {
        mutableState.value.prompt?.let { shown ->
            // It came and went while Verde was locked or in the background: nothing to tell.
            if (!shown.auto || shown.seen || !shown.phase.final) return
        }
        val next = nextSignIn(hosts.state.value.rows.map { it.saved.id }, mutableState.value.hosts, asked)
        next?.let { asked += signInKey(it.hostId!!, it.requestId!!) }
        mutableState.update { it.copy(prompt = next) }
    }

    /** The sheet is in front of a person. */
    fun seen() = mutableState.update { s -> s.copy(prompt = s.prompt?.copy(seen = true)) }

    /** Someone asked to see a request: a link, a scanned code, a notification or a list row. */
    fun open(target: SignInOpen) {
        opening?.cancel()
        opening = scope.launch {
            var hostId = target.hostId
            var requestId = target.requestId
            if (target.link != null) {
                show(SignInPrompt())
                // Right after a cold start the pairings are still being read.
                withTimeoutOrNull(HOSTS_WAIT_MS) { hosts.state.first { !it.loading && it.rows.none(::settling) } }
                val paired = hosts.state.value.rows.filter { it.view?.auth_state == "paired" }
                val link = try {
                    links.resolve(SignInLinkRequest(link = target.link, hosts = paired.map { SignInLinkHost(it.saved.id, it.view?.runtime_id) }))
                } catch (e: CancellationException) { throw e } catch (_: Throwable) { null }
                if (link?.status != "ok") {
                    show(SignInPrompt(phase = if (link?.status == "unknown_host") SignInPhase.NotPaired else SignInPhase.BadLink))
                    return@launch
                }
                hostId = link.host_id
                requestId = link.request_id
            }
            if (hostId == null || requestId == null) return@launch
            openRequest(hostId, requestId)
        }
    }

    private suspend fun openRequest(id: String, requestId: String) {
        val shown = mutableState.value.prompt
        // Already on screen: keep the choices made so far.
        if (shown != null && shown.hostId == id && shown.requestId == requestId && (shown.request != null && !shown.phase.final)) return
        val known = mutableState.value.hosts[id]?.data
        val request = known?.takeIf { it.state == "ready" }?.requests?.find { it.request_id == requestId }
        val label = hosts.state.value.rows.find { it.saved.id == id }?.saved?.label.orEmpty()
        val prompt = SignInPrompt(hostId = id, requestId = requestId, computer = label)
        if (request != null) {
            show(prompt.copy(computer = known.host.ifBlank { label }, phase = SignInPhase.Ask, request = request, since = 0))
            return
        }
        show(prompt)
        withTimeoutOrNull(HOSTS_WAIT_MS) { hosts.state.first { s -> !s.loading && s.rows.none { it.saved.id == id && settling(it) } } }
        val row = hosts.state.value.rows.find { it.saved.id == id }
        if (row == null || row.view != null && row.view.auth_state != "paired") {
            show(prompt.copy(phase = SignInPhase.NotPaired))
            return
        }
        val core = try { withTimeoutOrNull(HOSTS_WAIT_MS) { hosts.core(id) } } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        val query = core?.let {
            try {
                it.send { n, w -> EventSigninRefresh(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString()) }
                read(it)
            } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        }
        if (query == null) {
            show(prompt.copy(phase = SignInPhase.Failed))
            return
        }
        show(prompt.copy(since = query.order))
        apply(id, query)
    }

    private fun show(prompt: SignInPrompt) {
        if (prompt.hostId != null && prompt.requestId != null) asked += signInKey(prompt.hostId, prompt.requestId)
        mutableState.update { it.copy(prompt = prompt) }
    }

    fun retry() {
        val prompt = mutableState.value.prompt ?: return
        open(SignInOpen(hostId = prompt.hostId, requestId = prompt.requestId))
    }

    /** Closing answers nothing: the request waits in Browser sign-in until its time is over. */
    fun dismiss() {
        opening?.cancel()
        mutableState.update { it.copy(prompt = null) }
        offer()
    }

    /** A person's tap on Allow or Deny under [requestId]. A tap that comes after the sheet moved on does nothing. */
    fun answer(requestId: String, allow: Boolean, remember: Boolean, preset: String) {
        val prompt = mutableState.value.prompt ?: return
        val request = prompt.request ?: return
        val hostId = prompt.hostId ?: return
        if (request.request_id != requestId || prompt.phase != SignInPhase.Ask || prompt.sending) return
        mutableState.update { it.copy(prompt = prompt.copy(sending = true, error = null)) }
        scope.launch {
            val answered = try { send(hostId, request, allow, remember, preset) }
                catch (e: CancellationException) { throw e } catch (_: Exception) { Answered(error = UNCONFIRMED) }
            mutableState.update { s ->
                val shown = s.prompt
                if (shown == null || shown.hostId != hostId || shown.requestId != request.request_id || !shown.sending) return@update s
                val next = shown.copy(sending = false, phase = answered.phase ?: shown.phase, error = answered.error)
                // Without an answer the list decides whether the request still waits.
                s.copy(prompt = if (answered.phase != null) next else s.hosts[hostId]?.let { signInStep(next, it) } ?: next)
            }
        }
    }

    private class Answered(val phase: SignInPhase? = null, val error: String? = null)

    private suspend fun send(hostId: String, request: SignInRequest, allow: Boolean, remember: Boolean, preset: String): Answered {
        val core = withTimeoutOrNull(HOSTS_WAIT_MS) { hosts.core(hostId) } ?: return Answered(error = NOT_CONNECTED)
        val id = UUID.randomUUID().toString()
        try {
            core.send { n, w ->
                EventSigninDecide(now_ms = n, wall_time_ms = w, intent_id = id, request_id = request.request_id,
                    match_code = request.match_code, allow = allow, remember = remember, preset = preset)
            }
        } catch (_: CoreInputRejected) { return Answered(error = NOT_CONNECTED) }
        val op = withTimeoutOrNull(ANSWER_WAIT_MS) { awaitOperation(core, id) } ?: return Answered(error = UNCONFIRMED)
        if (op.state != "succeeded") return Answered(error = op.error?.message ?: UNCONFIRMED)
        return when (read(core)?.data?.answer?.takeIf { it.intent_id == id }?.outcome) {
            "allowed" -> Answered(SignInPhase.Allowed)
            "denied" -> Answered(SignInPhase.Denied)
            "gone" -> Answered(SignInPhase.Gone)
            else -> Answered(error = UNCONFIRMED)
        }
    }

    /** Signs one browser out, after its confirmation. */
    fun revoke(hostId: String, deviceId: String) {
        mutableState.update { it.copy(notices = it.notices - hostId) }
        scope.launch {
            val error = try {
                val core = withTimeoutOrNull(HOSTS_WAIT_MS) { hosts.core(hostId) }
                if (core == null) NOT_CONNECTED else {
                    val id = UUID.randomUUID().toString()
                    core.send { n, w -> EventSigninRevoke(now_ms = n, wall_time_ms = w, intent_id = id, device_id = deviceId) }
                    val op = withTimeoutOrNull(ANSWER_WAIT_MS) { awaitOperation(core, id) }
                    if (op?.state == "succeeded") null else op?.error?.message ?: UNCONFIRMED
                }
            } catch (e: CancellationException) { throw e }
            catch (_: CoreInputRejected) { NOT_CONNECTED }
            catch (_: Exception) { UNCONFIRMED }
            if (error != null) mutableState.update { it.copy(notices = it.notices + (hostId to error)) }
        }
    }

    fun refresh(hostId: String) {
        scope.launch {
            try {
                hosts.core(hostId)?.send { n, w -> EventSigninRefresh(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString()) }
            } catch (e: CancellationException) { throw e } catch (_: Exception) { }
        }
    }

    override fun onCleared() { scope.cancel() }

    private fun settling(row: HostRow) = !row.fatal && (row.view == null || row.view.auth_state == "loading")

    private companion object {
        const val HOSTS_WAIT_MS = 10_000L
        const val ANSWER_WAIT_MS = 60_000L
        const val NOT_CONNECTED = "Not connected. Nothing was changed."
        const val UNCONFIRMED = "Couldn't confirm that it worked. Look at the browser before you try again."
    }
}
