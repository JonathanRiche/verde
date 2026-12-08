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
