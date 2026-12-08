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

/** Keep findings behind the model's acknowledgement, including the gap before response.created. */
internal class LiveResponseGate {
    private var active = false
    private var pending = 0
    private val mutableIdle = kotlinx.coroutines.flow.MutableStateFlow(true)
    val idle: kotlinx.coroutines.flow.StateFlow<Boolean> = mutableIdle
    private fun changed() { mutableIdle.value = !active && pending == 0 }
    fun requested() { pending++; changed() }
    fun started() { if (!active) { if (pending > 0) pending--; active = true }; changed() }
    fun finished() { if (active) active = false else if (pending > 0) pending--; changed() }
    fun cancelRequested() { if (pending > 0) pending--; changed() }
    fun reset() { active = false; pending = 0; changed() }
}
