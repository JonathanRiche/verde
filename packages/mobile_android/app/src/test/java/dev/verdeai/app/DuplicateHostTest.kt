package dev.verdeai.app

import android.os.Looper
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Re-pairing a host used to leave a dead "My host" next to a live "My host": two identical labels,
 * a red offline line for the dead one over a working list, and questions that seemed to depend on
 * which duplicate was picked. Labels, merging, the line's scope and question delivery are covered
 * here as pure rules and through a real [HostsModel] with fake cores.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class DuplicateHostTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val store = MemoryStore()
    private val cores = ConcurrentHashMap<String, FakeCore>()
    private val specs = ConcurrentHashMap<String, Spec>()
    private lateinit var model: HostsModel

    private data class Spec(val runtime: String?, val origin: String?, val live: Boolean, val auth: String = "paired")

    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); condition() }

    private fun seed(hosts: List<SavedHost>, active: String) {
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(hosts, active))
        for (host in hosts) for (record in listOf("credential", "profile")) store.values["vc/1/${host.id}/$record"] = "Zml4dHVyZQ=="
    }

    private fun launch() {
        compose.runOnUiThread {
            model = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = HostsModel(store) { saved ->
                    val fake = FakeCore(saved, specs[saved.id] ?: Spec(null, null, live = true)).also { cores[saved.id] = it }
                    CoreHost.create(dev.verdeai.core.Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), fake)
                } as T
            })[HostsModel::class.java]
            model.foreground(true)
        }
        await { !model.state.value.loading && model.state.value.rows.all { it.view?.lifecycle == Lifecycle.foreground } }
    }

    private fun savedCatalog() = CoreJson.decodeFromString<HostCatalog>(store.values[HostsModel.CATALOG_KEY]!!)

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        if (::model.isInitialized) await { cores.values.all { it.freed } }
    }

    // ---- Labels ----

    @Test fun pairLinksNameTheMachineAndNeverRepeatALabel() {
        val link = "verde://pair?host=https%3A%2F%2Frichetech.tail1234.ts.net%3A8443&grant_id=$GRANT#code=$CODE"
        assertEquals("https://richetech.tail1234.ts.net:8443", pairLinkOrigin(link))
        assertEquals("https://10.0.0.5:8443", pairLinkOrigin("https://verdeai.dev/pair?grant_id=$GRANT&host=https%3A%2F%2F10.0.0.5%3A8443#code=$CODE"))
        assertNull(pairLinkOrigin("https://example.com/pair?host=x#code=$CODE"))
        assertNull(pairLinkOrigin("verde://pair?grant_id=$GRANT#code=$CODE"))
        assertEquals("richetech", machineLabelFromOrigin("https://richetech.tail1234.ts.net:8443"))
        assertEquals("10.0.0.5", machineLabelFromOrigin("https://10.0.0.5:8443"))
        assertNull(machineLabelFromOrigin(null))
        assertEquals("richetech", defaultPairLabel(link, listOf("My host")))
        assertEquals("richetech 2", defaultPairLabel(link, listOf("My host", "Richetech")))
        assertEquals("My host 2", defaultPairLabel("not a link", listOf("My host")))
        assertEquals("My host 3", uniqueHostLabel("My host", listOf("My host", "my host 2")))
    }

    @Test fun loadedCatalogsWithTwinLabelsGetSuffixes() {
        val hosts = listOf(SavedHost("a", "My host"), SavedHost("b", "My host"), SavedHost("c", "Work"), SavedHost("d", "my host"))
        assertEquals(listOf("My host", "My host 2", "Work", "my host 3"), disambiguateHostLabels(hosts).map { it.label })
        val distinct = listOf(SavedHost("a", "A"), SavedHost("b", "B"))
        assertSame(distinct[0], disambiguateHostLabels(distinct)[0])
    }

    @Test fun aMergeKeepsTheUsersNameAndDropsTieBreakSuffixes() {
        val origin = "https://richetech.tail1.ts.net"
        assertEquals("My host", mergedHostLabel("My host 2", origin, "My host", null))
        assertEquals("Work Mac", mergedHostLabel("richetech", origin, "Work Mac", origin))
        assertEquals("richetech", mergedHostLabel("richetech", origin, "My host", origin))
        assertEquals("Studio", mergedHostLabel("Studio", origin, "Work Mac", origin))
    }

    // ---- Same-runtime detection ----

    private fun row(id: String, runtime: String?, origin: String? = null, phase: String = "ready", auth: String = "paired",
                    fatal: Boolean = false, trust: Boolean = false) =
        HostRow(SavedHost(id, id), view(id, runtime, origin, phase, auth, trust), fatal = fatal)

    @Test fun onlyStaleEntriesForTheSameRuntimeAreRetired() {
        // The dead re-pair duplicate goes to the live entry, whatever its order.
        assertEquals(listOf(StaleHost("old", "new")), staleDuplicateHosts(listOf(row("old", RT, phase = "failed"), row("new", RT)), "new", null))
        assertEquals(listOf(StaleHost("old", "new")), staleDuplicateHosts(listOf(row("old", RT, phase = "failed"), row("new", RT)), "old", null))
        // A revoked old pairing (repair_required) is the common re-pair shape.
        assertEquals(listOf(StaleHost("old", "new")), staleDuplicateHosts(listOf(row("old", RT, phase = "failed", auth = "repair_required"), row("new", RT)), "new", null))
        // A reinstalled host keeps its origin but gets a new runtime id.
        assertEquals(listOf(StaleHost("old", "new")),
            staleDuplicateHosts(listOf(row("old", RT, "https://h.ts.net/", phase = "failed"), row("new", RT2, "https://H.ts.net")), "new", null))
        // Two live entries merge only on the same runtime id; the active one is kept.
        assertEquals(listOf(StaleHost("b", "a")), staleDuplicateHosts(listOf(row("a", RT), row("b", RT)), "a", null))
        assertEquals(emptyList<StaleHost>(), staleDuplicateHosts(listOf(row("a", RT, "https://h"), row("b", RT2, "https://h")), "a", null))
        // Different machines, nothing live, mid-pairing, mid-removal, fatal or trust review: untouched.
        assertEquals(emptyList<StaleHost>(), staleDuplicateHosts(listOf(row("a", RT), row("b", RT2, phase = "failed")), "a", null))
        assertEquals(emptyList<StaleHost>(), staleDuplicateHosts(listOf(row("a", RT, phase = "failed"), row("b", RT, phase = "failed")), "a", null))
        assertEquals(emptyList<StaleHost>(), staleDuplicateHosts(listOf(row("a", RT), row("b", RT, phase = "failed")), "a", "b"))
        assertEquals(emptyList<StaleHost>(), staleDuplicateHosts(listOf(row("a", RT), row("b", RT, auth = "signing_out", phase = "failed")), "a", null))
        assertEquals(emptyList<StaleHost>(), staleDuplicateHosts(listOf(row("a", RT), row("b", RT, phase = "failed", fatal = true)), "a", null))
        assertEquals(emptyList<StaleHost>(), staleDuplicateHosts(listOf(row("a", RT), row("b", RT, phase = "failed", trust = true)), "a", null))
    }

    // ---- Through HostsModel ----

    @Test fun aDeadRePairDuplicateIsForgottenAndFoldedIntoTheLiveHost() {
        seed(listOf(SavedHost("old", "My host"), SavedHost("new", "My host")), active = "new")
        specs["old"] = Spec(RT, "https://richetech.ts.net:8443", live = false)
        specs["new"] = Spec(RT, "https://richetech.ts.net:8443", live = true)
        launch()
        await { model.state.value.rows.map { it.saved.id } == listOf("new") && !model.state.value.busy }
        assertEquals(1, cores.getValue("old").events.count { it is EventForgetHost })
        assertFalse(cores.getValue("new").events.any { it is EventForgetHost || it is EventSignOut })
        // The tie-break suffix added at load goes away once the twin is gone.
        assertEquals("My host", model.state.value.rows.single().saved.label)
        assertEquals("new", model.state.value.active)
        assertEquals(HostCatalog(listOf(SavedHost("new", "My host")), "new"), savedCatalog())
        assertFalse(store.values.containsKey("vc/1/old/credential"))
        assertTrue(store.values.containsKey("vc/1/new/credential"))
    }

    @Test fun anActiveDeadDuplicateHandsSelectionToTheLiveHost() {
        seed(listOf(SavedHost("new", "richetech"), SavedHost("old", "Work Mac")), active = "old")
        specs["old"] = Spec(RT, "https://richetech.ts.net", live = false, auth = "repair_required")
        specs["new"] = Spec(RT, "https://richetech.ts.net", live = true)
        launch()
        await { model.state.value.rows.map { it.saved.id } == listOf("new") && !model.state.value.busy }
        assertEquals("new", model.state.value.active)
        // The user's own name for the machine survives the merge.
        assertEquals("Work Mac", savedCatalog().hosts.single().label)
    }

    @Test fun twoMachinesKeepBothEntriesWithDistinctLabels() {
        seed(listOf(SavedHost("a", "My host"), SavedHost("b", "My host")), active = "a")
        specs["a"] = Spec(RT, "https://a.ts.net", live = true)
        specs["b"] = Spec(RT2, "https://b.ts.net", live = false)
        launch()
        assertEquals(listOf("My host", "My host 2"), model.state.value.rows.map { it.saved.label })
        assertEquals(listOf("My host", "My host 2"), savedCatalog().hosts.map { it.label })
        assertTrue(cores.values.none { core -> core.events.any { it is EventForgetHost } })
    }

    @Test fun aPairLinkAddsTheMachineByNameAndRenamesTheFirstSlot() {
        seed(listOf(SavedHost("a", "richetech")), active = "a")
        specs["a"] = Spec(RT, "https://richetech.ts.net", live = true)
        launch()
        compose.runOnIdle { model.receiveLink("verde://pair?host=https%3A%2F%2Frichetech.ts.net&grant_id=$GRANT#code=$CODE") }
        await { model.state.value.rows.size == 2 && !model.state.value.busy }
        assertEquals("richetech 2", model.state.value.rows.last().saved.label)
        assertEquals(listOf("richetech", "richetech 2"), savedCatalog().hosts.map { it.label })
        // Renaming onto another machine's name is refused rather than creating twins.
        val added = model.state.value.rows.last().saved.id
        compose.runOnIdle { model.rename(added, "RICHETECH") }
        await { model.state.value.error != null && !model.state.value.busy }
        assertEquals("richetech 2", savedCatalog().hosts.last().label)
    }

    @Test fun theFirstLaunchSlotIsNamedAfterTheMachineItPairsWith() {
        specs["primary"] = Spec(null, null, live = false, auth = "unpaired")
        launch()
        assertEquals("My host", model.state.value.rows.single().saved.label)
        compose.runOnIdle { model.receiveLink("verde://pair?host=https%3A%2F%2Fstudio.tail1.ts.net&grant_id=$GRANT#code=$CODE") }
        await { model.state.value.rows.single().saved.label == "studio" && !model.state.value.busy }
        assertEquals("studio", savedCatalog().hosts.single().label)
    }

    // ---- The offline line belongs to the selected device ----

    private fun device(id: String, phase: String = "ready", connection: String = "ready", notice: Boolean = false,
                       auth: String = "paired", questions: List<ChatQuestionCard> = emptyList()) =
        DeviceProjection(id, id, HostRow(SavedHost(id, id), view(id, null, null, phase, auth).copy(connection = connection, connection_notice = notice)),
            WorkspacesView(emptyList(), false, false, null, HistoryView("", emptyList(), null, false, null)), null, null, synced = true,
            questions = questions)

    @Test fun anotherDevicesOutageIsAQuietBadgeNotALine() {
        val dead = device("old", phase = "failed", connection = "reconnecting", notice = true)
        val live = device("new")
        val state = DevicesState(listOf(dead, live), loaded = true, active = "new")
        assertEquals(DeviceStatus.Offline, deviceStatus(dead, true))
        assertFalse(isProminentDevice("old", "new", ListFilter(), 2))
        assertFalse(showsDeviceLine(DeviceStatus.Offline, prominent = false))
        assertFalse(showsDeviceLine(DeviceStatus.Reconnecting, prominent = false))
        assertEquals(listOf("old"), quietOfflineDevices(state, ListFilter()).map { it.hostId })
        // Selected, filtered to, or alone, it is the device the list is about and gets its line.
        assertTrue(showsDeviceLine(DeviceStatus.Offline, isProminentDevice("old", "old", ListFilter(), 2)))
        assertTrue(isProminentDevice("old", "new", ListFilter(device = "old"), 1))
        assertTrue(isProminentDevice("old", "new", ListFilter(wsHost = "old", wsId = "w"), 2))
        assertEquals(emptyList<String>(), quietOfflineDevices(state.copy(active = "old"), ListFilter()).map { it.hostId })
        assertEquals(emptyList<String>(), quietOfflineDevices(state, ListFilter(device = "old")).map { it.hostId })
        // Loading and needs-attention lines stay for every device; online never has one.
        assertTrue(showsDeviceLine(DeviceStatus.Loading, prominent = false))
        assertTrue(showsDeviceLine(DeviceStatus.NeedsAttention, prominent = false))
        assertFalse(showsDeviceLine(DeviceStatus.Online, prominent = true))
    }

    // ---- Questions come from every connected host, whichever is selected ----

    private fun card(id: String, thread: String = "t") = ChatQuestionCard(id, "ws", thread, "turn", "Pick one", "open", emptyList())

    @Test fun needsYouCollectsQuestionsFromEveryConnectedHost() {
        val dead = device("old", phase = "failed", connection = "reconnecting", notice = true, questions = listOf(card("stale")))
        val live = device("new", questions = listOf(card("q1"), card("q1")))
        val other = device("other", questions = listOf(card("q2", "t2")))
        // The selected entry being the dead twin changes nothing: delivery follows each host's own state.
        val got = deliveredQuestions(listOf(dead, live, other), networkAvailable = true)
        assertEquals(listOf("new" to "q1", "other" to "q2"), got.map { (d, c) -> d.hostId to c.id })
        assertTrue(deliversQuestions(live, true))
        assertFalse(deliversQuestions(dead, true))
        assertFalse(deliversQuestions(device("revoked", auth = "repair_required", questions = listOf(card("r"))), true))
        assertFalse(deliversQuestions(device("gone", auth = "signed_out"), true))
        assertEquals(emptyList<Pair<DeviceProjection, ChatQuestionCard>>(), deliveredQuestions(listOf(live), networkAvailable = false))
    }

    @Test fun questionListFailuresAreLoggedWithoutDetailAndThrottled() {
        val lines = mutableListOf<String>()
        val previous = QuestionLog.sink
        QuestionLog.reset()
        QuestionLog.sink = { lines += it }
        try {
            QuestionLog.failure("question_list", "timeout", nowMs = 1_000)
            QuestionLog.failure("question_list", "timeout", nowMs = 2_000)
            QuestionLog.failure("question_list", "decode", nowMs = 3_000)
            QuestionLog.failure("question_list", "decode", nowMs = 70_000)
            assertEquals(listOf("question_list failed kind=timeout", "question_list failed kind=decode", "question_list failed kind=decode"), lines)
        } finally {
            QuestionLog.sink = previous
            QuestionLog.reset()
        }
    }

    private class MemoryStore : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    /** A host whose stored pin names [Spec.runtime]; live hosts are ready, dead ones failed after the notice. */
    private class FakeCore(val saved: SavedHost, spec: Spec) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        @Volatile var freed = false
        private var row = view(saved.id, spec.runtime, spec.origin, if (spec.live) "ready" else "failed", spec.auth)
            .copy(lifecycle = Lifecycle.background, connection = if (spec.live) "ready" else "reconnecting", connection_notice = !spec.live)
        private var op: Operation? = null
        private var record = "credential"
        private var sequence = 0
        private fun delete() = EffectSecureStoreDelete("delete-${sequence++}", "1", "vc/1/${saved.id}/$record")
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            val effects = mutableListOf<Effect>()
            when (decoded) {
                is EventForeground -> row = row.copy(lifecycle = Lifecycle.foreground)
                is EventBackground -> row = row.copy(lifecycle = Lifecycle.background)
                is EventForgetHost -> {
                    check(decoded.host_id == saved.id)
                    op = Operation(decoded.intent_id, "pending", null)
                    row = row.copy(auth_state = "signing_out", error = null)
                    effects.add(delete())
                }
                is EventSecureStoreDone -> {
                    if (record == "credential") { record = "profile"; effects.add(delete()) }
                    else { row = row.copy(auth_state = "signed_out"); op = op!!.copy(state = "succeeded") }
                }
                else -> Unit
            }
            effects.add(EffectStateChanged("view", "1", "1", listOf("hosts", "operations")))
            return CoreJson.encodeToString(EffectBatch(1, "1", effects)).encodeToByteArray()
        }
        override fun query(host: Long, selector: String) = (if (selector == "operations")
            CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(listOfNotNull(op)), null))
        else CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), listOfNotNull(op)), null))).encodeToByteArray()
        override fun free(host: Long) { freed = true }
    }

    companion object {
        const val RT = "0123456789abcdef0123456789abcdef"
        const val RT2 = "fedcba9876543210fedcba9876543210"
        const val GRANT = "00112233445566778899aabbccddeeff"
        val CODE = "ab".repeat(32)

        fun view(id: String, runtime: String?, origin: String?, phase: String, auth: String = "paired", trust: Boolean = false) =
            HostView(id, id, origin, runtime, null, phase, Lifecycle.foreground, auth, if (phase == "ready") "ready" else "loading",
                emptyList(), listOf("chat:read"), null,
                if (trust) TrustProposal("p", origin ?: "https://x", "00".repeat(32), runtime ?: RT) else null, false, null)
    }
}
