package dev.verdeai.app

import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class LiveHandoffCallsTest {
    @Test fun findingsWaitForTheAcknowledgementToFinishIncludingTheResponseStartGap() {
        val gate = LiveResponseGate()
        gate.started() // original tool-calling response
        gate.requested() // queued acceptance + response.create
        gate.finished() // original response.done arrives before the acknowledgement starts
        assertFalse(gate.idle.value)
        gate.started()
        assertFalse(gate.idle.value)
        gate.finished()
        assertTrue(gate.idle.value)
        gate.requested() // first findings reserves the response, blocking another relay
        assertFalse(gate.idle.value)
        gate.cancelRequested() // failed socket write retains the finding for retry
        assertTrue(gate.idle.value)
        gate.reset() // reconnect
        assertTrue(gate.idle.value)
    }

    /** Feeds the gate a provider's messages the way a call does. */
    private fun LiveResponseGate.hear(proto: LiveProtocol, message: String) = proto.parse(message).forEach { event ->
        when (event) {
            is LiveEvent.Audio, is LiveEvent.AssistantText, LiveEvent.ResponseStarted -> started()
            is LiveEvent.ToolCall -> called()
            LiveEvent.TurnDone -> finished()
            else -> {}
        }
    }
    private fun LiveResponseGate.answer(proto: LiveProtocol, id: String) =
        answered(proto.toolResult(id, "companion_status", buildJsonObject {}).drop(1))

    @Test fun findingsAreSpokenAfterGeminiGoesOnInTheTurnThatCalledATool() {
        val proto = GeminiLive()
        val call = """{"toolCall":{"functionCalls":[{"id":"f1","name":"ask_companion","args":{}},{"id":"f2","name":"companion_status","args":{}}]}}"""
        val speech = """{"serverContent":{"outputTranscription":{"text":"On it."}}}"""
        val done = """{"serverContent":{"turnComplete":true}}"""
        val gate = LiveResponseGate()
        // It speaks, calls two tools, and goes on in the same turn.
        gate.hear(proto, speech)
        gate.hear(proto, call)
        gate.answer(proto, "f1")
        gate.answer(proto, "f2")
        assertEquals("Gemini is never asked to go on", emptyList<String>(), gate.takeAsk())
        assertFalse(gate.idle.value)
        gate.hear(proto, speech)
        gate.hear(proto, done)
        assertTrue("the companion's findings would wait until the user speaks again", gate.idle.value)
        // The turn ended with the calls: their results start one new turn.
        gate.hear(proto, call)
        assertFalse(gate.idle.value)
        gate.answer(proto, "f1")
        gate.answer(proto, "f2")
        assertFalse(gate.idle.value)
        gate.hear(proto, speech)
        gate.hear(proto, done)
        assertTrue(gate.idle.value)
    }

    @Test fun theModelIsAskedToGoOnOnceAfterAllItsToolCalls() {
        val proto = OpenAiRealtime(ga = false)
        fun call(id: String) = """{"type":"response.function_call_arguments.done","call_id":"$id","name":"companion_status","arguments":"{}"}"""
        val gate = LiveResponseGate()
        gate.hear(proto, """{"type":"response.created"}""")
        gate.hear(proto, call("c1"))
        gate.answer(proto, "c1")
        assertEquals("refused while the response is still open", emptyList<String>(), gate.takeAsk())
        gate.hear(proto, call("c2"))
        gate.hear(proto, """{"type":"response.done"}""")
        assertEquals("c2 has no result yet", emptyList<String>(), gate.takeAsk())
        assertFalse(gate.idle.value)
        gate.answer(proto, "c2")
        assertEquals(1, gate.takeAsk().size)
        assertEquals("asked once", emptyList<String>(), gate.takeAsk())
        assertFalse(gate.idle.value)
        gate.hear(proto, """{"type":"response.created"}""")
        gate.hear(proto, """{"type":"response.done"}""")
        assertTrue(gate.idle.value)
        // A repeated call and a failed write leave nothing behind.
        gate.called()
        gate.dropped()
        assertTrue(gate.idle.value)
    }

    @Test(timeout = 5_000) fun delayedDuplicateAndReconnectReplayShareOneHandoffButNewFollowupRuns() = runBlocking {
        val calls = LiveHandoffCalls()
        val proto = OpenAiRealtime(ga = true)
        val wire = """{"type":"response.function_call_arguments.done","call_id":"call-1","name":"ask_companion","arguments":"{\"request\":\"what shipped\"}"}"""
        val event = proto.parse(wire).single() as LiveEvent.ToolCall
        val gate = CompletableDeferred<Unit>()
        var starts = 0
        suspend fun work(): JsonObject { starts++; gate.await(); return buildJsonObject { put("accepted", true); put("request_id", "request-$starts") } }
        val first = async { calls.result(this, event.callId) { work() } }
        val duplicate = async { calls.result(this, event.callId) { work() } }
        yield()
        gate.complete(Unit)
        val accepted = first.await()
        assertEquals(accepted, duplicate.await())
        assertEquals(1, starts)
        assertEquals(accepted, calls.result(this, event.callId) { work() }) // provider reconnect replay
        val acknowledgement = proto.toolResult(event.callId, event.name, accepted)
        val findings = proto.inject("Request request-1\n" + companionUpdate("The companion redesign shipped. Broader redesign is deferred."))
        assertTrue(acknowledgement.first().contains("function_call_output"))
        assertTrue(findings.first().contains("Broader redesign is deferred"))
        calls.result(this, "new-user-followup") { work() }
        assertEquals(2, starts)
        calls.clear()
    }
}
