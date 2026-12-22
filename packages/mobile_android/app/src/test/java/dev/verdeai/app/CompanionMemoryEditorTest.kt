package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonElement
import org.junit.Assert.*
import org.junit.Test

/** Memory saves name the version the draft started from. */
class CompanionMemoryEditorTest {
    private val view = CompanionMemoryView(
        companion_id = "m", loaded = true, soul = "calm", memory = "- tea",
        topics = listOf(CompanionMemoryTopic(name = "verde", body = "the app", fingerprint = "t1")),
        fingerprints = CompanionMemoryViewFingerprints(soul = "s1", user = "u1", memory = "m1"),
    )

    @Test fun eachFileCarriesItsOwnVersion() {
        assertEquals(MemoryFile("soul", "calm", "s1"), memoryFile(view, "soul"))
        assertEquals(MemoryFile("user", "", "u1"), memoryFile(view, "user"))
        assertEquals(MemoryFile("memory", "- tea", "m1"), memoryFile(view, "memory"))
        assertEquals(MemoryFile("topics/verde", "the app", "t1"), memoryFile(view, "topics/verde"))
        assertNull(memoryFile(view, "topics/gone"))
    }

    @Test fun sizeLimitCountsUtf8Bytes() {
        val exact = "a".repeat(MEMORY_MAX_BYTES)
        assertFalse(isMemoryTooLarge(exact))
        assertTrue(isMemoryTooLarge(exact + "a"))
        assertTrue(isMemoryTooLarge("\uD83D\uDE00".repeat(20_000)))
    }

    @Test fun saveSendsTheVersionAndKeepsTheConflictCode() = runBlocking {
        val core = object : CompanionCore {
            override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
            override val operations = MutableStateFlow<OperationsQuery?>(null)
            val sent = mutableListOf<EventCompanionMemoryWrite>()
            override suspend fun query(selector: String) = views.value[selector] ?: error("missing")
            override suspend fun send(event: (Long, Long) -> Event) {
                val e = event(1, 2) as? EventCompanionMemoryWrite ?: return
                sent += e
                operations.value = OperationsQuery(1, "${sent.size}",
                    OperationsView(listOf(Operation(e.intent_id, "failed", LocalError(code = "memory_conflict", message = "changed")))), null)
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            core.views.value = mapOf(COMPANION_SELECTOR to CoreJson.encodeToJsonElement(CompanionQuery.serializer(),
                CompanionQuery(1, "1", CompanionView(loaded = true, can_edit = true, companions = listOf(CompanionEntry("m", "Moss")), crew = CompanionCrew()), null)))
            val session = CompanionSession(core, scope)
            assertTrue(isMemoryConflict(session.writeMemory("m", "soul", "mine", "s1")))
            assertEquals("s1", core.sent.single().expected_fingerprint)
            session.writeMemory("m", "soul", "mine", null)
            assertNull(core.sent.last().expected_fingerprint)
        } finally {
            scope.cancel()
        }
    }
}
