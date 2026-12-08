package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.json.JsonElement
import org.junit.Assert.*
import org.junit.Test

/** Pure JVM tests for companion shortcut visibility, status mapping, and workspace filtering. */
class CompanionShortcutLogicTest {
    private fun shortcut(count: Int, needs: Int = 0, status: CompanionsStatus = CompanionsStatus.Ready, onOpen: () -> Unit = {}) =
        CompanionShortcut(count, needs, AvatarSpec(), onOpen, status)

    @Test fun theRowNeedsOnlyThePrefAndAHostTheCardNeedsALoadedEmptyList() {
        assertTrue(companionShortcutVisible(prefOn = true, hostSelected = true))
        assertFalse(companionShortcutVisible(prefOn = false, hostSelected = true))
        assertFalse(companionShortcutVisible(prefOn = true, hostSelected = false))
        assertTrue(homeCompanionCardVisible(shortcut(0)))
        assertFalse(homeCompanionCardVisible(shortcut(1)))
        assertFalse(homeCompanionCardVisible(shortcut(0, status = CompanionsStatus.Loading)))
        assertFalse(homeCompanionCardVisible(shortcut(0, status = CompanionsStatus.Unsupported)))
        assertFalse(homeCompanionCardVisible(null))
        assertEquals("Companions, create your first companion", companionShortcutLabel(shortcut(0)))
        assertEquals("Companions, 2 need you", companionShortcutLabel(shortcut(2, needs = 2)))
        assertEquals("Companions", companionShortcutLabel(shortcut(2)))
        assertEquals("Companions, $COMPANIONS_UPDATE_TEXT", companionShortcutLabel(shortcut(0, status = CompanionsStatus.Unsupported)))
    }

    @Test fun statusFollowsTheCoreView() {
        assertEquals(CompanionsStatus.Loading, companionsStatus(null))
        assertEquals(CompanionsStatus.Loading, companionsStatus(CompanionView(loading = true, crew = CompanionCrew())))
        assertEquals(CompanionsStatus.Ready, companionsStatus(CompanionView(loaded = true, crew = CompanionCrew())))
        assertEquals(CompanionsStatus.Unsupported, companionsStatus(CompanionView(supported = false, crew = CompanionCrew())))
        // An outdated tailnet gateway refuses `companion.list` with `forbidden`.
        assertEquals(CompanionsStatus.Unsupported, companionsStatus(CompanionView(crew = CompanionCrew(),
            error = LocalError(domain = "companion", code = "forbidden", message = "", rpc_code = "forbidden"))))
        assertEquals(CompanionsStatus.Failed, companionsStatus(CompanionView(crew = CompanionCrew(),
            error = LocalError(domain = "companion", code = "network", message = ""))))
    }

    /** The bug's path: the host answers `companion.list` with no companions; the list loads and the row + card appear. */
    @Test fun anEmptyCompanionListLoadsAndShowsTheRowAndTheCard() = runBlocking {
        val core = object : CompanionCore {
            override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
            override val operations = MutableStateFlow<OperationsQuery?>(null)
            override suspend fun query(selector: String) = views.value[selector] ?: error("missing")
            override suspend fun send(event: (Long, Long) -> Event) {
                if (event(1, 2) !is EventCompanionRefresh) return
                // What the core projects after `companion.list` → {revision:1, active_id:"", companions:[]}.
                views.value = mapOf(COMPANION_SELECTOR to CoreJson.parseToJsonElement("""{"api_version":1,"revision":"2","error":null,"data":{
                    "loaded":true,"loading":false,"saving":false,"supported":true,"can_edit":true,"revision":1,"active_id":"",
                    "companions":[],"busy_ids":[],"last_created":null,"crew":{"workspace_id":"","thread_id":"","links":[],"loaded":false,"loading":false,"error":null},
                    "brain_switch":null,"error":null}}"""))
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            core.views.value = mapOf(COMPANION_SELECTOR to CoreJson.parseToJsonElement("""{"api_version":1,"revision":"1","error":null,"data":{
                "loaded":false,"loading":false,"saving":false,"supported":true,"can_edit":false,"revision":0,"active_id":"","companions":[],
                "crew":{}}}"""))
            val session = CompanionSession(core, scope)
            assertEquals(CompanionsStatus.Loading, companionsStatus(session.view.value))
            session.refresh()
            val state = CompanionUiState(view = session.view.value)
            assertTrue(state.available)
            assertEquals(CompanionsStatus.Ready, companionsStatus(state.view))
            val row = shortcut(state.companions!!.size, status = companionsStatus(state.view))
            assertTrue(homeCompanionCardVisible(row))
            assertEquals("Companions, create your first companion", companionShortcutLabel(row))
        } finally { scope.cancel() }
    }

    @Test fun theCompanionsRowStandsForTheCompanionsWorkspace() {
        fun ws(id: String, label: String) = Workspace(id, label, "/$id", true, emptyList(), emptyList())
        val all = listOf(ws("w1", "verde"), ws(COMPANIONS_WORKSPACE_ID, "Companions"))
        assertEquals(listOf("w1"), withoutCompanionsWorkspace(all, companionsRow = true).map { it.workspace_id })
        assertEquals(all, withoutCompanionsWorkspace(all, companionsRow = false))
    }
}
