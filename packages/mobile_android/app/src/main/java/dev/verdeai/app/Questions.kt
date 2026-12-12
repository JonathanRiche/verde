package dev.verdeai.app

import dev.verdeai.core.*
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.channels.Channel
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*

@Serializable
internal data class ChatQuestionCard(
    val id: String,
    val workspace_id: String,
    val thread_id: String,
    val turn_id: String,
    val title: String,
    val status: String,
    val questions: List<ChatQuestion>,
    val answers: List<QuestionResponse>? = null,
)

@Serializable
internal data class ChatQuestion(
    val id: String,
    val question: String,
    val kind: String,
    val options: List<QuestionOption> = emptyList(),
    val allow_other: Boolean = false,
    val default: List<String> = emptyList(),
)

@Serializable
internal data class QuestionOption(
    val id: String,
    val label: String,
    val description: String? = null,
    val recommended: Boolean = false,
)

internal data class QuestionForm(
    val card: ChatQuestionCard,
    val drafts: Map<String, QuestionDraft> = emptyMap(),
    val sending: Boolean = false,
    val failed: Boolean = false,
)

internal suspend fun questionList(host: CoreHost, threadId: String? = null): List<ChatQuestionCard>? {
    val intent = UUID.randomUUID().toString()
    return try {
        host.send { n, w -> EventQuestionList(now_ms = n, wall_time_ms = w, intent_id = intent, thread_id = threadId) }
        if (withTimeoutOrNull(20_000) { awaitOperation(host, intent) }?.state != "succeeded") return null
        val data = host.query("questions:$intent").jsonObject["data"]?.jsonObject?.get("items") ?: return null
        CoreJson.decodeFromJsonElement<List<ChatQuestionCard>>(data)
    } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
}

internal suspend fun answerQuestion(host: CoreHost, id: String, answers: List<QuestionResponse>): ChatQuestionCard? {
    val intent = UUID.randomUUID().toString()
    return try {
        host.send { n, w -> EventQuestionAnswer(now_ms = n, wall_time_ms = w, intent_id = intent, id = id, answers = answers) }
        if (withTimeoutOrNull(30_000) { awaitOperation(host, intent) }?.state != "succeeded") return null
        val data = host.query("questions:$intent").jsonObject["data"] ?: return null
        CoreJson.decodeFromJsonElement<ChatQuestionCard>(data).takeIf { it.id == id && it.status == "resolved" }
    } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
}

private fun canKeepQuestions(view: HostView?) = view?.auth_state == "paired" && view.trust_proposal == null &&
    "chat:read" in view.scopes

private fun canReadQuestions(view: HostView?) = canKeepQuestions(view) && hostReady(view) &&
    view?.lifecycle == Lifecycle.foreground && "chat.questions.v1" in view.capabilities

internal fun reconcileQuestions(forms: List<QuestionForm>, cards: List<ChatQuestionCard>) =
    cards.filter { it.status == "open" }.map { card -> forms.find { it.card == card } ?: QuestionForm(card) }

/** One inbox per paired host. The sidebar and transcript edit the same in-memory form. */
internal class QuestionInbox(private val scope: CoroutineScope) {
    private val mutableForms = MutableStateFlow<List<QuestionForm>>(emptyList())
    val forms = mutableForms.asStateFlow()
    private val refresh = Channel<Unit>(Channel.CONFLATED)
    private val mutableWritable = MutableStateFlow(false)
    val writable = mutableWritable.asStateFlow()
    private var core: CoreHost? = null
    private var generation = 0

    fun reload() { refresh.trySend(Unit) }

    suspend fun follow(host: CoreHost) {
        host.hosts.map { it?.data?.items?.firstOrNull() }.distinctUntilChanged().collectLatest { view ->
            core = null
            mutableWritable.value = "chat:write" in view?.scopes.orEmpty()
            if (!canKeepQuestions(view)) mutableForms.value = emptyList()
            if (!canReadQuestions(view)) return@collectLatest
            core = host
            // No question change stream. Serialize reads and stop on background, disconnect or wipe.
            while (currentCoroutineContext().isActive) {
                val before = generation
                val cards = questionList(host)
                if (cards != null && generation == before) mutableForms.update { reconcileQuestions(it, cards) }
                val busy = forms.value.isNotEmpty() || host.home.value?.data?.items.orEmpty().any { it.can_stop }
                withTimeoutOrNull(if (busy) 3_000L else 10_000L) { refresh.receive() }
            }
        }
    }

    fun edit(card: ChatQuestionCard, id: String, draft: QuestionDraft) {
        mutableForms.update { forms -> forms.map {
            if (it.card == card && !it.sending) it.copy(drafts = it.drafts + (id to draft)) else it
        } }
    }

    fun submit(card: ChatQuestionCard, answers: List<QuestionResponse>) {
        val form = forms.value.find { it.card == card && !it.sending } ?: return
        val host = core?.takeIf { writable.value }
        mutableForms.update { it.map { f -> if (f == form) form.copy(sending = host != null, failed = host == null) else f } }
        if (host == null) return
        scope.launch {
            val resolved = answerQuestion(host, card.id, answers)
            generation++
            mutableForms.update { forms -> forms.mapNotNull {
                when {
                    it.card != card -> it
                    resolved != null -> null
                    else -> it.copy(sending = false, failed = true)
                }
            } }
            reload()
        }
    }

    /** Fetch history when entering this chat and when its open questions change, including remote answers. */
    suspend fun followThread(host: CoreHost, workspace: String, thread: String, visible: StateFlow<Boolean>,
                             publish: (List<ChatQuestionCard>) -> Unit) {
        combine(host.hosts, visible, forms) { query, shown, list ->
            if (!shown || !canReadQuestions(query?.data?.items?.firstOrNull())) null
            else list.map { it.card }.filter { it.workspace_id == workspace && it.thread_id == thread }
        }.distinctUntilChanged().collectLatest { pending ->
            if (pending == null) {
                if (!canKeepQuestions(host.hosts.value?.data?.items?.firstOrNull())) publish(emptyList())
                return@collectLatest
            }
            val cards = questionList(host, thread) ?: return@collectLatest
            val matching = cards.filter { it.workspace_id == workspace && it.thread_id == thread }
            publish(matching.filter { it.status == "resolved" })
            if (matching.any { it.status == "open" && it !in pending }) reload()
        }
    }
}

/** Committed rows carry the turn prefix even if the provider's tool text is hidden or grouped. */
internal fun questionAnchor(card: ChatQuestionCard, rows: List<ChatRow>): String? {
    val prefix = "turn:${card.turn_id}:"
    val turn = rows.filter { row ->
        val id = row.message_id ?: row.id
        id.startsWith(prefix) || id == "${card.turn_id}:user"
    }
    return (turn.lastOrNull { it.tool?.title?.contains("ask_user") == true }
        ?: turn.firstOrNull { it.role == "user" } ?: turn.firstOrNull())?.id
}
