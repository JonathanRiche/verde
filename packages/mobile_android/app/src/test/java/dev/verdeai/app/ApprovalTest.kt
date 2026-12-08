package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * D-09 approval decision rules over real core `thread:` projections recorded from the core's
 * approval harness (fixtures/d09/README.md).
 */
class ApprovalTest {
    private val store = Store()

    @Test fun sharedHelpersForNotificationActions() = runBlocking {
        // D-14 path: read the open thread's approval straight from the core, then decide it.
        val fake = ApprovalCore(SavedHost("alpha", "Studio")).also { it.thread = "approval-command" }
        val host = CoreHost.create(
            dev.verdeai.core.Config(1, "alpha", "Studio", null, null, 1, "", 0uL),
            EffectExecutor(store, "alpha", clock = { 1L }, wallClock = { 1000L }),
            fake,
        )
        try {
            val target = currentApprovalTarget(host, WS, THREAD)!!
            assertEquals(ApprovalTarget(WS, THREAD, "fixture-turn", "call-cmd"), target)
            val result = decideApproval(host, target, ApprovalDecision.Deny, intentId = "intent-1")
            assertEquals(DecideResult.Sent("intent-1"), result)
            val event = fake.events.filterIsInstance<EventApprovalDecide>().single()
            assertEquals(EventApprovalDecideDecision.deny, event.decision); assertEquals("intent-1", event.intent_id)
            // A pending decision is not re-offered as a target.
            assertNull(currentApprovalTarget(host, WS, THREAD))
            fake.thread = "approval-resolved"
            assertNull(currentApprovalTarget(host, WS, THREAD))
        } finally { host.close() }
    }

    @Test fun phaseRules() {
        val idle = Fixtures.thread("approval-command").data!!.approval!!
        val pending = Fixtures.thread("approval-pending").data!!.approval!!
        val stale = Fixtures.thread("approval-stale").data!!.approval!!
        val failed = Fixtures.thread("approval-failed").data!!.approval!!
        assertEquals("idle", idle.resolution); assertEquals("pending", pending.resolution)
        assertEquals("failed", stale.resolution); assertTrue(staleApprovalError(stale.error))
        assertEquals("failed", failed.resolution); assertFalse(staleApprovalError(failed.error))
        assertEquals("uncertain", failed.error?.delivery)
        assertNull(Fixtures.thread("approval-resolved").data!!.approval)

        val sending = LocalDecision(idle.key, ApprovalDecision.Approve, LocalDecision.State.Sending)
        assertEquals(ApprovalPhase.Idle, approvalPhase(idle, null))
        assertEquals(ApprovalPhase.Sending(ApprovalDecision.Approve), approvalPhase(idle, sending))
        assertEquals(ApprovalPhase.Sending(ApprovalDecision.Approve), approvalPhase(pending, sending))
        assertEquals(ApprovalPhase.Sending(null), approvalPhase(pending, null))
        assertEquals(ApprovalPhase.Sent(ApprovalDecision.Approve), approvalPhase(pending, sending.copy(state = LocalDecision.State.Sent)))
        assertEquals(ApprovalPhase.Stale, approvalPhase(stale, sending))
        assertEquals(ApprovalPhase.Stale, approvalPhase(idle, sending.copy(state = LocalDecision.State.Stale)))
        assertEquals(ApprovalPhase.Failed(ApprovalDecision.Approve, true), approvalPhase(failed, sending))
        // A decision for another call never leaks onto this card.
        assertEquals(ApprovalPhase.Idle, approvalPhase(idle, sending.copy(key = "other")))
        assertTrue(ApprovalPhase.Idle.canDecide()); assertTrue(ApprovalPhase.Failed(null, false).canDecide())
        assertFalse(ApprovalPhase.Sending(null).canDecide()); assertFalse(ApprovalPhase.Stale.canDecide())
    }

    private object Fixtures {
        fun read(name: String) = ApprovalTest::class.java.getResource("/fixtures/d09/$name")!!.readText()
        private val texts = ConcurrentHashMap<String, String>()
        fun text(name: String): String = texts.getOrPut(name) { read("$name.json") }
        fun thread(name: String): ThreadQuery = CoreJson.decodeFromString(text(name))
    }

    private class Store : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    private class ApprovalCore(val saved: SavedHost) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        val operations = ConcurrentHashMap<String, Operation>()
        @Volatile var thread = "approval-command"
        private val row = HostView(saved.id, saved.label, null, null, null, "idle", Lifecycle.background, "paired", "empty",
            emptyList(), emptyList(), null, null, false, null)
        private var sequence = 0
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            if (decoded is EventApprovalDecide) {
                thread = "approval-pending"
                operations[decoded.intent_id] = Operation(decoded.intent_id, "pending", null)
            }
            val scopes = listOf("hosts", "operations", "home", "workspaces", chatSelector("thread", WS, THREAD), chatSelector("composer", WS, THREAD))
            return CoreJson.encodeToString(EffectBatch(1, "1", listOf(EffectStateChanged("s${sequence++}", "1", "1", scopes)))).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "hosts" -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), operations.values.toList()), null))
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector.startsWith("thread:") -> Fixtures.text(thread)
            else -> NOT_FOUND
        }.encodeToByteArray()
        override fun free(host: Long) {}
    }

    companion object {
        const val WS = "chat-fixture-ws"
        const val THREAD = "chat-fixture-thread"
        private const val NOT_FOUND = """{"api_version":1,"revision":"1","data":null,"error":{"domain":"input","code":"not_found","message":"Unknown thread."}}"""
    }
}
