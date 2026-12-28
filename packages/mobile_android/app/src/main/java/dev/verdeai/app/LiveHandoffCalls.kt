package dev.verdeai.app

import kotlinx.coroutines.*
import kotlinx.serialization.json.*

/** A provider may replay a function call after reconnect. Its identity owns one handoff. */
internal class LiveHandoffCalls {
    private val calls = mutableMapOf<String, Deferred<JsonObject>>()
    suspend fun result(scope: CoroutineScope, id: String, work: suspend () -> JsonObject): JsonObject {
        if (id.isEmpty()) return work()
        val task = calls[id] ?: run {
            scope.async(start = CoroutineStart.LAZY) { work() }.also { calls[id] = it }
        }
        return task.await()
    }
    fun clear() { calls.values.forEach { it.cancel() }; calls.clear() }
}

/**
 * Keep findings behind the model's acknowledgement, including the gap before response.created.
 * Also decides when the model is asked to go on after its tool calls: once, when the response that
 * made them is over and every call has its result. An earlier or second request is refused, and no
 * response would ever answer it.
 */
internal class LiveResponseGate {
    private var active = false
    private var pending = 0
    private var calls = 0
    private var ask = emptyList<String>()
    private val mutableIdle = kotlinx.coroutines.flow.MutableStateFlow(true)
    val idle: kotlinx.coroutines.flow.StateFlow<Boolean> = mutableIdle
    private fun changed() { mutableIdle.value = !active && pending == 0 && calls == 0 && ask.isEmpty() }
    fun requested() { pending++; changed() }
    fun started() { if (!active) { if (pending > 0) pending--; active = true }; changed() }
    fun finished() { if (active) active = false else if (pending > 0) pending--; changed() }
    fun cancelRequested() { if (pending > 0) pending--; changed() }
    /** The model called a tool; [answered] or [dropped] follows. */
    fun called() { calls++; changed() }
    /**
     * The call's result is sent. [next] asks the model to go on ([takeAsk]). Without it (Gemini) the
     * model goes on by itself: in the turn it still has open, else in one new turn.
     */
    fun answered(next: List<String>) {
        if (calls > 0) calls--
        if (next.isNotEmpty()) ask = next else if (!active) pending = maxOf(pending, 1)
        changed()
    }
    /** The call gets no result here (a repeat, or a failed write). */
    fun dropped() { if (calls > 0) calls--; changed() }
    /** The messages that ask the model to go on, once they are due; they count as requested. */
    fun takeAsk(): List<String> {
        if (active || pending > 0 || calls > 0 || ask.isEmpty()) return emptyList()
        return ask.also { ask = emptyList(); requested() }
    }
    fun reset() { active = false; pending = 0; calls = 0; ask = emptyList(); changed() }
}
