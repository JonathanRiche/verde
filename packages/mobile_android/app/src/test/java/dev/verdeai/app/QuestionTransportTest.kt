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
            val rev = requests.size.toString()
            return CoreJson.encodeToString(EffectBatch(1, rev, listOf(EffectStateChanged(rev, "1", rev, listOf("operations"))))).encodeToByteArray()
        }

        override fun query(host: Long, selector: String): ByteArray {
            val rev = requests.size.toString()
            val result = if (selector == "operations") {
                val items = replies.keys.map { Operation(it, "succeeded", null) }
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
                val result = answerQuestion(host, bridge.card.id, answers)
                assertEquals(answers, result?.answers)
                assertEquals(emptyList<ChatQuestionCard>(), questionList(host))
                assertEquals(listOf(result), questionList(host, "t"))
                assertEquals(1, bridge.requests.count { it is EventQuestionAnswer })
                for (action in QuestionAction.entries) {
                    bridge.card = bridge.card.copy(status = "open", answers = null, actions = listOf(action.wire))
                    val closed = answerQuestion(host, bridge.card.id, emptyList(), action)
                    assertEquals(action.result, closed?.status)
                    val event = bridge.requests.last() as EventQuestionAnswer
                    assertEquals(action.wire, event.action)
                    assertTrue(event.answers.isEmpty())
                    assertTrue(questionList(host)!!.isEmpty())
                }
                assertNull(answerQuestion(host, bridge.card.id, answers, QuestionAction.Delegate))
            }
        } finally { host.close() }
    }
}
