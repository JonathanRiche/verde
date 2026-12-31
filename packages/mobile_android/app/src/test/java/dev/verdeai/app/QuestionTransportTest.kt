package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.serialization.encodeToString
import org.junit.Assert.*
import org.junit.Test

/** Exercise event serialization, receipt lookup and intent-specific selectors through CoreHost. */
class QuestionTransportTest {
    private class Bridge : CoreBridge {
        var card = ChatQuestionCard("card", "w", "t", "u", "Review", "open",
            listOf(ChatQuestion("note", "Anything else?", "text")))
        val requests = mutableListOf<Event>()
        private val replies = mutableMapOf<String, String>()
        private val refused = mutableMapOf<String, String>()
        /** The next answer fails with this code. */
        var refusal: String? = null

        override fun create(config: ByteArray) = 1L
        override fun free(host: Long) {}
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val request = CoreJson.decodeFromString<Event>(event.decodeToString())
            requests.add(request)
            when (request) {
                is EventQuestionList -> {
                    val visible = if (request.thread_id == card.thread_id || card.status == "open") listOf(card) else emptyList()
                    replies[request.intent_id] = CoreJson.encodeToString(mapOf("items" to visible))
                }
                is EventQuestionAnswer -> {
                    check(request.id == card.id)
                    refusal?.let { code -> refused[request.intent_id] = code; refusal = null; return changed() }
                    val status = when (request.action) {
                        "delegate" -> "delegated"
                        "snooze" -> "snoozed"
                        "dismiss" -> "dismissed"
                        else -> "resolved"
                    }
                    card = card.copy(status = status, answers = request.answers)
                    replies[request.intent_id] = CoreJson.encodeToString(card)
                }
                is EventShutdown -> return CoreJson.encodeToString(EffectBatch(1, "1", emptyList())).encodeToByteArray()
                else -> error("Unexpected intent")
            }
            return changed()
        }

        private fun changed(): ByteArray {
            val rev = requests.size.toString()
            return CoreJson.encodeToString(EffectBatch(1, rev, listOf(EffectStateChanged(rev, "1", rev, listOf("operations"))))).encodeToByteArray()
        }

        override fun query(host: Long, selector: String): ByteArray {
            val rev = requests.size.toString()
            val result = if (selector == "operations") {
                val items = replies.keys.map { Operation(it, "succeeded", null) } +
                    refused.map { (id, code) -> Operation(id, "failed", LocalError("rpc", "failed", "Refused", rpc_code = code)) }
                CoreJson.encodeToString(OperationsQuery(1, rev, OperationsView(items), null))
            } else {
                val reply = replies.getValue(selector.removePrefix("questions:"))
                """{"api_version":1,"revision":"$rev","data":$reply,"error":null}"""
            }
            return result.encodeToByteArray()
        }
    }

    @Test fun globalAndThreadReadsRemainSeparateAcrossSubmission() = runBlocking {
        val store = object : SecureStore {
            override suspend fun get(key: String): String? = null
            override suspend fun put(key: String, value: String) {}
            override suspend fun delete(key: String) {}
        }
        val bridge = Bridge()
        val host = CoreHost.create(Config(1, "host", "Test", null, null, 1, "", 0uL),
            EffectExecutor(store, "host", { 10L }, { 1000L }), bridge)
        try {
            withTimeout(5_000) {
                val inbox = async { questionList(host) }
                val transcript = async { questionList(host, "t") }
                assertEquals(listOf(bridge.card), inbox.await())
                assertEquals(listOf(bridge.card), transcript.await())
                val answers = listOf(QuestionResponse("note", emptyList(), text = "All set"))
                val result = answerQuestion(host, bridge.card.id, answers).card
                assertEquals(answers, result?.answers)
                assertEquals(emptyList<ChatQuestionCard>(), questionList(host))
                assertEquals(listOf(result), questionList(host, "t"))
                assertEquals(1, bridge.requests.count { it is EventQuestionAnswer })
                for (action in QuestionAction.entries) {
                    bridge.card = bridge.card.copy(status = "open", answers = null, actions = listOf(action.wire))
                    val closed = answerQuestion(host, bridge.card.id, emptyList(), action).card
                    assertEquals(action.result, closed?.status)
                    val event = bridge.requests.last() as EventQuestionAnswer
                    assertEquals(action.wire, event.action)
                    assertTrue(event.answers.isEmpty())
                    assertTrue(questionList(host)!!.isEmpty())
                }
                assertNull(answerQuestion(host, bridge.card.id, answers, QuestionAction.Delegate).card)
            }
        } finally { host.close() }
    }

    private suspend fun host(bridge: Bridge): CoreHost {
        val store = object : SecureStore {
            override suspend fun get(key: String): String? = null
            override suspend fun put(key: String, value: String) {}
            override suspend fun delete(key: String) {}
        }
        return CoreHost.create(Config(1, "host", "Test", null, null, 1, "", 0uL), EffectExecutor(store, "host", { 10L }, { 1000L }), bridge)
    }

    @Test fun rememberGoesOutVerbatimOnlyWithDelegateAndRefusalsKeepTheirCode() = runBlocking {
        val bridge = Bridge()
        val host = host(bridge)
        try {
            withTimeout(5_000) {
                val offer = QuestionOffer(companion_id = "cmp", runtime_id = "", workspace_id = "ws", decision_type = "shovel-size", preview = "Moss · Shovel Builder")
                bridge.refusal = "scope_changed"
                assertEquals(QuestionOutcome(error = "scope_changed"), answerQuestion(host, "card", emptyList(), QuestionAction.Delegate, offer.wire()))
                assertEquals("open", bridge.card.status)
                bridge.refusal = "conflict"
                assertTrue(alreadyAnswered(answerQuestion(host, "card", emptyList(), QuestionAction.Delegate).error))
                // Never with an answer: nothing is sent at all.
                val before = bridge.requests.size
                val text = listOf(QuestionResponse("note", emptyList(), text = "Hi"))
                assertNull(answerQuestion(host, "card", text, null, offer.wire()).card)
                assertEquals(before, bridge.requests.size)
                assertEquals("delegated", answerQuestion(host, "card", emptyList(), QuestionAction.Delegate, offer.wire()).card?.status)
                // This computer's empty runtime_id goes back as it came.
                assertEquals(QuestionRemember("", "ws", "shovel-size"), (bridge.requests.last() as EventQuestionAnswer).remember)
            }
        } finally { host.close() }
    }

    @Test fun aRefusalKeepsTheCardOpenAndSaysWhy() = runBlocking {
        val bridge = Bridge()
        val host = host(bridge)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            withTimeout(5_000) {
                bridge.card = bridge.card.copy(actions = listOf("delegate"), remember = QuestionOffer(workspace_id = "ws", decision_type = "shovel-size", preview = "p"))
                val inbox = QuestionInbox(scope)
                inbox.seed(listOf(bridge.card), remembers = true)
                bridge.refusal = "scope_changed"
                assertFalse(inbox.send(host, "card", emptyList(), QuestionAction.Delegate, bridge.card.offer!!.wire()))
                val form = inbox.forms.value.single()
                assertEquals("scope_changed", form.error)
                assertTrue(form.failed && !form.sending)
                // The host's new offer replaces the old one; what was typed stays.
                inbox.edit(bridge.card, "note", QuestionDraft(input = "typed"))
                inbox.seed(listOf(bridge.card.copy(remember = bridge.card.remember!!.copy(decision_type = "shovel-colour"), updated_at_ms = 9)), remembers = true)
                assertEquals("typed", inbox.forms.value.single().drafts["note"]?.input)
                assertEquals("shovel-colour", inbox.forms.value.single().card.offer?.decision_type)
            }
        } finally { host.close(); scope.cancel() }
    }
}
