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
    val ask: String? = null,
    val why: String? = null,
    val companion_id: String? = null,
    val companion_name: String? = null,
    val companion_thread_id: String? = null,
    val context_message_id: String? = null,
    val actions: List<String>? = null,
) {
    val companionId get() = companion_id?.takeIf { it.isNotBlank() }
    val contextThread get() = companion_thread_id?.takeIf { it.isNotBlank() } ?: thread_id
    fun belongsTo(workspace: String, thread: String) = workspace_id == workspace && contextThread == thread
    fun supports(action: QuestionAction) = action.wire in actions.orEmpty()
}

internal enum class QuestionAction(val wire: String, val result: String) {
    Snooze("snooze", "snoozed"), Dismiss("dismiss", "dismissed"), Delegate("delegate", "delegated");

    fun label(name: String?): String = when (this) {
        Snooze -> "Snooze"
        Dismiss -> "Dismiss"
        Delegate -> "Let ${name?.takeIf { it.isNotBlank() } ?: "my companion"} decide"
    }
}

internal fun HostView?.supportsQuestions() = "chat.questions.v1" in this?.capabilities.orEmpty()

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

/**
 * Question reads stay quiet in the UI (the next poll retries), but a failing feed must be visible in
 * logcat. Only the failure kind is logged: never ids, titles, hosts or payloads. Repeats of the
 * same kind are throttled so a broken host's polling can't flood the log.
 */
internal object QuestionLog {
    private const val TAG = "VerdeQuestions"
    private const val REPEAT_MS = 60_000L
    private var last: String? = null
    private var lastAtMs = 0L
    @Volatile var sink: (String) -> Unit = { message -> try { android.util.Log.w(TAG, message) } catch (_: RuntimeException) { } }

    @Synchronized fun failure(operation: String, kind: String, nowMs: Long = System.currentTimeMillis()) {
        val key = "$operation:$kind"
        if (key == last && nowMs - lastAtMs < REPEAT_MS) return
        last = key
        lastAtMs = nowMs
        sink("$operation failed kind=$kind")
    }

    @Synchronized fun reset() { last = null; lastAtMs = 0L }
}

private fun failureKind(e: Exception) = when (e) {
    is kotlinx.serialization.SerializationException, is IllegalArgumentException -> "decode"
    is CoreInputRejected -> "rejected"
    else -> "bridge"
}

internal suspend fun questionList(host: CoreHost, threadId: String? = null): List<ChatQuestionCard>? {
    val intent = UUID.randomUUID().toString()
    return try {
        host.send { n, w -> EventQuestionList(now_ms = n, wall_time_ms = w, intent_id = intent, thread_id = threadId) }
        val op = withTimeoutOrNull(20_000) { awaitOperation(host, intent) }
        if (op == null) { QuestionLog.failure("question_list", "timeout"); return null }
        if (op.state != "succeeded") { QuestionLog.failure("question_list", "operation_${op.state}" + (op.error?.code?.let { ":$it" } ?: "")); return null }
        val data = host.query("questions:$intent").jsonObject["data"]?.jsonObject?.get("items")
        if (data == null) { QuestionLog.failure("question_list", "missing_result"); return null }
        CoreJson.decodeFromJsonElement<List<ChatQuestionCard>>(data)
    } catch (e: CancellationException) { throw e } catch (e: Exception) {
        QuestionLog.failure("question_list", failureKind(e))
        null
    }
}

internal suspend fun answerQuestion(host: CoreHost, id: String, answers: List<QuestionResponse>,
                                    action: QuestionAction? = null): ChatQuestionCard? {
    if ((action == null) != answers.isNotEmpty()) return null
    val intent = UUID.randomUUID().toString()
    return try {
        host.send { n, w -> EventQuestionAnswer(now_ms = n, wall_time_ms = w, intent_id = intent, id = id, answers = answers, action = action?.wire) }
        if (withTimeoutOrNull(30_000) { awaitOperation(host, intent) }?.state != "succeeded") return null
        val data = host.query("questions:$intent").jsonObject["data"] ?: return null
        CoreJson.decodeFromJsonElement<ChatQuestionCard>(data).takeIf { it.id == id && it.status == (action?.result ?: "resolved") }
    } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
}

private fun canKeepQuestions(view: HostView?) = view?.auth_state == "paired" && view.trust_proposal == null &&
    "chat:read" in view.scopes

private fun canReadQuestions(view: HostView?) = canKeepQuestions(view) && hostReady(view) &&
    view?.lifecycle == Lifecycle.foreground && view.supportsQuestions()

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
    private val inFlight = mutableSetOf<String>()
    // A detail request belongs to this host and the projected conversation only.
    val context = MutableStateFlow<ChatQuestionCard?>(null)
    // Only a successful global read can retire shade notifications after a cold start.
    private val mutableOpenIds = MutableStateFlow<Set<String>?>(null)
    val openIds = mutableOpenIds.asStateFlow()
    // Cards resolved locally in this session merge into the thread's resolved list right away
    // ("Answered: …") at their transcript anchor without waiting for a follow-up history fetch.
    private val mutableRecentlyResolved = MutableStateFlow<List<ChatQuestionCard>>(emptyList())
    val recentlyResolved = mutableRecentlyResolved.asStateFlow()

    fun reload() { refresh.trySend(Unit) }

    internal fun seed(cards: List<ChatQuestionCard>, writable: Boolean = true) {
        mutableWritable.value = writable
        mutableForms.value = reconcileQuestions(mutableForms.value, cards)
    }

    fun onPush() {
        // A poll that began before this push cannot retire its notification.
        generation++
        mutableOpenIds.value = null
        reload()
    }

    suspend fun follow(host: CoreHost) {
        host.hosts.map { it?.data?.items?.firstOrNull() }.distinctUntilChanged().collectLatest { view ->
            core = null
            mutableOpenIds.value = null
            mutableWritable.value = "chat:write" in view?.scopes.orEmpty()
            if (!canKeepQuestions(view)) {
                mutableForms.value = emptyList()
                mutableRecentlyResolved.value = emptyList()
                context.value = null
            }
            if (!canReadQuestions(view)) return@collectLatest
            core = host
            // No question change stream. Serialize reads and stop on background, disconnect or wipe.
            while (currentCoroutineContext().isActive) {
                val before = generation
                val cards = questionList(host)
                if (cards != null && generation == before) {
                    mutableForms.update { reconcileQuestions(it, cards) }
                    val ids = forms.value.mapTo(mutableSetOf()) { it.card.id }
                    mutableOpenIds.value = ids
                    context.update { request -> request?.takeIf { it.id in ids } }
                }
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

    fun submit(card: ChatQuestionCard, answers: List<QuestionResponse>, action: QuestionAction? = null) {
        if (action != null && !card.supports(action)) return
        if (forms.value.none { it.card == card && !it.sending }) return
        val host = core?.takeIf { writable.value }
        if (host == null) {
            mutableForms.update { forms -> forms.map { if (it.card == card) it.copy(failed = true) else it } }
            return
        }
        scope.launch { send(host, card.id, answers, action) }
    }

    /** Notification taps and inline forms share the same single submission and removal path. */
    suspend fun send(host: CoreHost, id: String, answers: List<QuestionResponse>, action: QuestionAction? = null): Boolean {
        if (!inFlight.add(id)) return false
        mutableForms.update { forms -> forms.map { if (it.card.id == id) it.copy(sending = true, failed = false) else it } }
        var resolved: ChatQuestionCard? = null
        try {
            resolved = answerQuestion(host, id, answers, action)
            return resolved != null
        } finally {
            val succeeded = resolved != null
            inFlight.remove(id)
            generation++
            if (succeeded) {
                resolved?.takeIf { it.status == "resolved" }?.let { card ->
                    mutableRecentlyResolved.update { prev -> prev.filterNot { it.id == card.id } + card }
                }
                mutableOpenIds.update { it?.minus(id) }
                context.update { request -> request?.takeUnless { it.id == id } }
            }
            mutableForms.update { forms -> forms.mapNotNull {
                when {
                    it.card.id != id -> it
                    succeeded -> null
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
            else list.map { it.card }.filter { it.belongsTo(workspace, thread) }
        }.distinctUntilChanged().collectLatest { pending ->
            if (pending == null) {
                if (!canKeepQuestions(host.hosts.value?.data?.items?.firstOrNull())) publish(emptyList())
                return@collectLatest
            }
            val cards = questionList(host, thread) ?: return@collectLatest
            val matching = cards.filter { it.belongsTo(workspace, thread) }
            publish(matching.filter { it.status == "resolved" })
            if (matching.any { it.status == "open" && it !in pending }) reload()
        }
    }
}

private fun isQuestionTool(row: ChatRow): Boolean {
    val title = row.tool?.title ?: return false
    return title.contains("ask_user") || title.contains("record_decision") || title.contains("answer_question")
}

private fun turnPrefixOf(messageId: String): String? = when {
    messageId.startsWith("turn:") && messageId.endsWith(":user") -> messageId.removeSuffix("user")
    !messageId.startsWith("turn:") && messageId.endsWith(":user") -> "turn:${messageId.removeSuffix("user")}"
    else -> null
}

/** Committed rows carry the turn prefix even if the provider's tool text is hidden or grouped. */
internal fun questionAnchor(card: ChatQuestionCard, rows: List<ChatRow>): String? {
    card.context_message_id?.takeIf { it.isNotBlank() }?.let { id ->
        val source = replySourceRow(id, rows)
        if (source != null) return source.id
        // Blocked child notifications and synthetic review wakes are hidden from the transcript,
        // but the companion's same turn still renders its tool calls (record_decision / answer_question).
        turnPrefixOf(id)?.let { prefix ->
            val sameTurn = rows.filter { (it.message_id ?: it.id).startsWith(prefix) }
            if (sameTurn.isNotEmpty()) return (sameTurn.lastOrNull(::isQuestionTool) ?: sameTurn.last()).id
        }
        if (card.status == "resolved") return null
    }
    if (card.turn_id.isNotBlank()) {
        val prefix = "turn:${card.turn_id}:"
        val turn = rows.filter { row ->
            val id = row.message_id ?: row.id
            id.startsWith(prefix) || id == "${card.turn_id}:user"
        }
        val found = (turn.lastOrNull(::isQuestionTool)
            ?: turn.firstOrNull { it.role == "user" }
            ?: turn.firstOrNull()?.takeIf { card.status == "open" })?.id
        if (found != null) return found
    }
    if (!card.companion_thread_id.isNullOrBlank() && card.id.isNotBlank()) {
        val reviewPrefix = "turn:child-event:question:review:${card.id}:"
        val reviewTurn = rows.filter { (it.message_id ?: it.id).startsWith(reviewPrefix) }
        if (reviewTurn.isNotEmpty()) return (reviewTurn.lastOrNull(::isQuestionTool) ?: reviewTurn.last()).id
    }
    return null
}

/**
 * History spans the whole chat. Resolved cards always settle into the transcript at their
 * rendered anchor (never pinned to the live tail); only open cards stay at the tail.
 */
internal fun questionInlines(
    items: List<TranscriptItem>,
    cards: List<ChatQuestionCard>,
    render: (ChatQuestionCard) -> TranscriptItem,
): List<InlineAt> {
    if (cards.isEmpty()) return emptyList()
    // Use the rendered rows: a source in the raw page can be filtered out or folded into live status.
    val visible = items.flatMap { item ->
        when (item) {
            is TranscriptItem.Message -> listOf(item.row)
            is TranscriptItem.Tool -> listOf(item.row)
            is TranscriptItem.ToolGroup -> item.rows
            is TranscriptItem.ChildNotice -> listOf(item.row)
            is TranscriptItem.Routine -> listOf(item.row)
            is TranscriptItem.DecisionResolved -> listOf(item.row)
            is TranscriptItem.Think -> listOf(item.row)
            is TranscriptItem.Diff -> listOf(item.row)
            is TranscriptItem.Notice -> listOf(item.row)
            is TranscriptItem.Usage -> listOf(item.row)
            is TranscriptItem.Voice -> item.rows
            is TranscriptItem.Background -> item.rows
            is TranscriptItem.CrewExchange -> item.rows
            else -> emptyList()
        }
    }
    return cards.mapNotNull { card ->
        when (card.status) {
            "open" -> InlineAt(render(card))
            "resolved" -> questionAnchor(card, visible)?.let { InlineAt(render(card), afterRowId = it) }
            else -> null
        }
    }
}
