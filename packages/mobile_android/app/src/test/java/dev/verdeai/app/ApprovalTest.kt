package dev.verdeai.app

import dev.verdeai.core.*
import androidx.compose.ui.graphics.Color
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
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

    private suspend fun withHost(fake: ApprovalCore, body: suspend (CoreHost) -> Unit) {
        val host = CoreHost.create(dev.verdeai.core.Config(1, "alpha", "Studio", null, null, 1, "", 0uL),
            EffectExecutor(store, "alpha", clock = { 1L }, wallClock = { 1000L }), fake)
        try { body(host) } finally { host.close() }
    }

    /** The next request is already on screen when the answer to the earlier one is refused. */
    @Test fun aRefusedAnswerIsSaidAndNeverReachesTheNextRequest() = runBlocking {
        val fake = ApprovalCore(SavedHost("alpha", "Studio"))
        fake.refuse = true
        withHost(fake) { host ->
            val views = MutableStateFlow(Fixtures.thread("approval-command").data)
            val scope = CoroutineScope(coroutineContext + Job())
            val controller = ApprovalController(scope, WS, THREAD, views, host = { host })
            yield()
            assertTrue(controller.decide(views.value!!.approval!!, ApprovalDecision.Approve))
            views.value = Fixtures.thread("approval-request").data
            val notice = withTimeout(5_000) { controller.outcome.filterNotNull().first() }
            assertEquals(ApprovalOutcome.Refused, notice.outcome)
            assertEquals("Your answer had no effect. That request is no longer waiting.", notice.outcome.text)
            assertEquals(ApprovalPhase.Idle, approvalPhase(views.value!!.approval!!, controller.local.value))
            assertEquals("call-cmd", fake.events.filterIsInstance<EventApprovalDecide>().single().call_id)
            scope.cancel()
        }
    }

    @Test fun requestPartsAndTheRealText() = runBlocking {
        val approval = Fixtures.thread("approval-request").data!!.approval!!
        val request = approval.request!!
        // The command that will run, not the one its own text spells.
        assertEquals("echo \"{ \\\"command\\\": \\\"ls\\\" }\" ‹U+202E›txt", request.text)
        assertEquals("List files", request.says); assertEquals("Claude", request.speaker)
        val fake = ApprovalCore(SavedHost("alpha", "Studio")).also { it.thread = "approval-request" }
        withHost(fake) { host ->
            val scope = CoroutineScope(coroutineContext + Job())
            val controller = ApprovalController(scope, WS, THREAD, MutableStateFlow(null), host = { host })
            // Marked: Copy asks the computer, and says so when it can't have the text.
            assertNull(controller.realText(approval))
            fake.approvalText = "echo \u202Etxt"
            assertEquals("echo \u202Etxt", controller.realText(approval))
            assertEquals(request.text, controller.realText(approval.copy(request = request.copy(exact = true))))
            assertEquals(approval.body, controller.realText(approval.copy(request = null)))
            scope.cancel()
        }
    }

    @Test fun cutTextSaysHowMuchIsHidden() {
        assertNull(moreLinesLabel("make", 0, 6, false))
        assertEquals("14 more lines · Show all", moreLinesLabel("make", 14, 6, false))
        assertEquals("1 more line · Show all", moreLinesLabel("make", 1, 6, false))
        assertEquals("Show less", moreLinesLabel("make", 14, 6, true))
        // Not measured yet: a long text is taken for cut.
        assertEquals("Show all", moreLinesLabel("x".repeat(500), null, 6, false))
        assertNull(moreLinesLabel("make", null, 6, false))
        // Tinting changes no character.
        val change = "--- a\n+++ a\n-one\n+two\n\n x"
        val tinted = approvalChangeText(change, Color.Green, Color.Red)
        assertEquals(change, tinted.text)
        assertEquals(2, tinted.spanStyles.size)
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
        val tooEarly = LocalDecision(idle.key, ApprovalDecision.ApproveRest, LocalDecision.State.Failed,
            LocalError(code = "remote_error", message = "Wait a moment before allowing the rest of this turn.", rpc_code = "too_early"))
        val earlyPhase = approvalPhase(idle, tooEarly)
        assertTrue(earlyPhase.canDecide())
        assertEquals("Wait a moment before allowing the rest of this turn.", phaseText(earlyPhase))
    }

    @Test fun approveRestAndAskAgainSendDedicatedEvents() = runBlocking {
        val fake = ApprovalCore(SavedHost("alpha", "Studio"))
        withHost(fake) { host ->
            val target = ApprovalTarget(WS, THREAD, "fixture-turn", "call-cmd")
            assertEquals(DecideResult.Sent("intent-rest"), decideApproval(host, target, ApprovalDecision.ApproveRest, intentId = "intent-rest"))
            val decideEvent = fake.events.filterIsInstance<EventApprovalDecide>().single()
            assertEquals(EventApprovalDecideDecision.approve_rest, decideEvent.decision)
            assertEquals("call-cmd", decideEvent.call_id)

            assertEquals(DecideResult.Sent("intent-ask"), askAgainTurn(host, WS, THREAD, "fixture-turn", intentId = "intent-ask"))
            val askEvent = fake.events.filterIsInstance<EventTurnAskAgain>().single()
            assertEquals("fixture-turn", askEvent.turn_id)
            assertEquals(WS, askEvent.workspace_id)
            assertEquals(THREAD, askEvent.thread_id)
        }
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
        /** The request was gone when the answer arrived. */
        @Volatile var refuse = false
        /** The open approval's real text; null fails `approval_text`. */
        @Volatile var approvalText: String? = null
        private val row = HostView(saved.id, saved.label, null, null, null, "idle", Lifecycle.background, "paired", "empty",
            emptyList(), emptyList(), null, null, false, null)
        private var sequence = 0
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            if (decoded is EventApprovalText) operations[decoded.intent_id] =
                if (approvalText != null) Operation(decoded.intent_id, "succeeded", null)
                else Operation(decoded.intent_id, "failed", LocalError(code = "stale_approval", message = ""))
            if (decoded is EventApprovalDecide && refuse) operations[decoded.intent_id] =
                Operation(decoded.intent_id, "failed", LocalError(code = "remote_error", message = "", rpc_code = "not_found"))
            else if (decoded is EventApprovalDecide) {
                thread = "approval-pending"
                operations[decoded.intent_id] = Operation(decoded.intent_id, "pending", null)
            }
            val scopes = listOf("hosts", "operations", "home", "workspaces", chatSelector("thread", WS, THREAD), chatSelector("composer", WS, THREAD))
            return CoreJson.encodeToString(EffectBatch(1, "1", listOf(EffectStateChanged("s${sequence++}", "1", "1", scopes)))).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "hosts" -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), operations.values.toList()), null))
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector.startsWith("thread:") && approvalText != null -> Fixtures.thread(thread).let { recorded ->
                CoreJson.encodeToString(recorded.copy(data = recorded.data!!.copy(approval = recorded.data!!.approval!!.copy(real = approvalText))))
            }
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
