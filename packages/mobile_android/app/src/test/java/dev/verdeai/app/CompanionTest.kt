package dev.verdeai.app

import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class CompanionTest {
    // ---- v2 JSON ----

    @Test fun companionQueryDecodesTheV2ViewAndIgnoresUnknownFields() {
        val query = CoreJson.decodeFromString(CompanionQuery.serializer(), """{
            "api_version":1,"revision":"9","error":null,"data":{
            "loaded":true,"loading":false,"saving":false,"supported":true,"can_edit":true,"revision":3,"active_id":"c2","future":1,
            "companions":[
              {"id":"c1","name":"Juniper","look":"moss","shape":"cube","color":"#ff3b3b","scope":"selected","scope_workspace_ids":["ws1"],
               "autonomy":"careful","provider":"claude","model":"opus","thread_id":"t1","workspace_id":"cws","orders":"Run tests.","sort_index":0,
               "lead":true,"needs_you":2,"budget":{"used":8,"limit":20,"extra_today":0,"day":"2026-12-02"}},
              {"id":"c2","name":"Otto"}],
            "busy_ids":[],"last_created":{"intent_id":"i1","companion_id":"c2"},
            "crew":{"workspace_id":"cws","thread_id":"t1","loaded":true,"loading":false,"error":null,"links":[
              {"link_id":"l1","workspace_id":"other","parent_workspace_id":"cws","local_thread_id":"child","title":"Fix CI","provider":"codex",
               "status":"waiting_approval","summary":"","updated_at_ms":5,"hidden":false}]}}}""")
        val view = query.data!!
        assertEquals(3L, view.revision)
        assertEquals("Otto", activeCompanion(view.companions, view.active_id)?.name)
        val juniper = view.companions[0]
        assertEquals(AvatarLook.Moss, juniper.avatarLook)
        assertEquals(AvatarSpec("moss", "cube", "#ff3b3b"), juniper.avatar)
        assertEquals(Autonomy.Careful, Autonomy.of(juniper.autonomy))
        assertEquals("1 workspace", scopeLabel(juniper))
        assertTrue(juniper.lead)
        assertEquals(2L, juniper.needs_you)
        // Missing fields take the v2 defaults: Cubby, cube, auto, all, steady.
        val otto = view.companions[1]
        assertEquals(AvatarSpec("cubby", "cube", "auto"), otto.avatar)
        assertEquals(CompanionScope.`all`, otto.scope)
        assertEquals("All workspaces", scopeLabel(otto))
        assertEquals(Autonomy.Steady, Autonomy.of(otto.autonomy))
        assertEquals("c2", view.last_created?.companion_id)
        assertEquals(ChildStatus.WaitingApproval, crewStatus(view.crew.links.single()))
    }

    @Test fun createEventEncodesTheContractFieldsAndNeverAScope() {
        val json = CoreJson.parseToJsonElement(CoreJson.encodeToString<Event>(EventCompanionCreate(now_ms = 1, wall_time_ms = 2, intent_id = "i",
            name = "Pip", look = "leo", shape = "cube", color = "auto", autonomy = "steady", provider = "claude", model = "opus"))).jsonObject
        assertEquals("companion_create", json["type"]!!.jsonPrimitive.content)
        assertEquals("Pip", json["name"]!!.jsonPrimitive.content)
        assertEquals("leo", json["look"]!!.jsonPrimitive.content)
        assertNull(json["scope"])
    }

    // ---- Pure rules ----

    @Test fun namesAreOneLineAndClippedTo32BytesWithoutSplittingCharacters() {
        assertEquals("Juniper", cleanCompanionName("  Juniper "))
        assertEquals("a b", cleanCompanionName("a\nb"))
        val emoji = "🌱".repeat(10) // 4 bytes each
        assertEquals("🌱".repeat(8), cleanCompanionName(emoji))
        assertEquals("é".repeat(16), clipUtf8("é".repeat(20), 32))
        assertEquals(1024, clipUtf8("x".repeat(2000), MAX_COMPANION_ORDERS_BYTES).length)
    }

    @Test fun namesMustBeNonEmptyAndUniqueIgnoringCase() {
        val list = listOf(CompanionEntry("a", "Juniper"), CompanionEntry("b", "Otto"))
        assertNotNull(companionNameProblem("  ", list))
        assertNotNull(companionNameProblem("juniper", list))
        assertNull(companionNameProblem("Juniper", list, exceptId = "a"))
        assertNull(companionNameProblem("Kai", list))
        assertEquals("Cubby", suggestedName(list, "Cubby"))
        assertEquals("Otto 2", suggestedName(list, "Otto"))
        // The dice never repeat a taken name or the current one.
        repeat(COMPANION_NAME_IDEAS.size) { i ->
            val rolled = rollName(list, "Kai") { i % it }
            assertTrue(rolled !in setOf("Juniper", "Otto", "Kai"))
        }
    }

    @Test fun activeFallsBackToTheFirstCompanion() {
        val list = listOf(CompanionEntry("a", "A"), CompanionEntry("b", "B"))
        assertEquals("b", activeCompanion(list, "b")?.id)
        assertEquals("a", activeCompanion(list, "gone")?.id)
        assertNull(activeCompanion(emptyList(), "a"))
    }

    @Test fun companionWorkspaceComesFromTheCoreThenTheThreadThenTheCompanionsWorkspace() {
        fun thread(ws: String, id: String) = ThreadSummary(ws, id, "", "codex", null, null, open = true, archived = false,
            last_activity_at_ms = null, status = "idle", history_bucket = "Today")
        val workspaces = listOf(Workspace("w1", "verde", "/v", true, emptyList(), listOf(thread("w1", "x"))),
            Workspace("cmp", "Companions", "/c", true, emptyList(), listOf(thread("cmp", "t"))))
        assertEquals("given", companionWorkspaceId(CompanionEntry("a", "A", thread_id = "t", workspace_id = "given"), workspaces))
        assertEquals("w1", companionWorkspaceId(CompanionEntry("a", "A", thread_id = "x"), workspaces))
        assertEquals("cmp", companionWorkspaceId(CompanionEntry("a", "A", thread_id = "unsynced"), workspaces))
        assertEquals("", companionWorkspaceId(CompanionEntry("a", "A"), workspaces.take(1)))
    }

    @Test fun patchesCarryOnlyChangedFields() {
        val entry = CompanionEntry("a", "Juniper", look = CompanionLook.`moss`, color = "auto", orders = "x")
        assertNull(CompanionPatch(name = "Juniper", look = "moss", color = "auto", orders = "x").against(entry))
        assertEquals(CompanionPatch(look = "cubby", shape = "heart"), CompanionPatch(name = "Juniper", look = "cubby", shape = "heart").against(entry))
        assertEquals(CompanionPatch(scope = "selected", scopeWorkspaceIds = listOf("w")),
            CompanionPatch(scope = "selected", scopeWorkspaceIds = listOf("w")).against(entry))
    }

    @Test fun avatarStateComesFromRealSignals() {
        assertEquals(CompanionState.Blocked, avatarStateOf(online = false, approval = true, working = true))
        assertEquals(CompanionState.Waiting, avatarStateOf(online = true, approval = true, working = true))
        assertEquals(CompanionState.Working, avatarStateOf(online = true, approval = false, working = true))
        assertEquals(CompanionState.Idle, avatarStateOf(online = true, approval = false, working = false))
        assertEquals(ArtPose.Approval, CompanionState.Waiting.pose)
        assertEquals(ArtPose.Paused, CompanionState.Blocked.pose)
        assertEquals(ArtPose.Idle, CompanionState.Thinking.pose)
    }

    @Test fun bubbleAreaGivesUpTopReserveBeforeFallingBehindKeyboard() {
        val area = bubbleArea(
            width = 800f, height = 400f, size = 56f,
            insetLeft = 0f, insetTop = 24f, insetRight = 0f, insetBottom = 260f,
            reserveTop = 64f, reserveBottom = 80f, margin = 12f,
        )
        assertEquals(72f, area.top, 0.01f)
        assertEquals(128f, area.bottom, 0.01f)
        assertTrue(area.bottom - area.top >= 56f)
    }

    @Test fun createPreselectsARealHarnessAndItsDefaultModel() {
        fun chat(provider: String?, model: String?, providers: List<ChatChoice>, models: List<ChatChoice> = emptyList(), loading: Boolean = false) =
            ManageNewChat(workspace_id = "w", selection = ChatSelection(provider = provider, model = model), providers = providers,
                catalogs = ChatCatalogs(models = models), loading = loading)
        val harnesses = listOf(ChatChoice("claude", "Claude"), ChatChoice("codex", "Codex"))
        assertNull(defaultHarness(null))
        assertEquals("codex", defaultHarness(chat("codex", null, harnesses)))
        assertEquals("claude", defaultHarness(chat(null, null, harnesses)))
        assertEquals("codex", defaultHarness(chat("gone", null, listOf(ChatChoice("claude", "Claude", enabled = false), ChatChoice("codex", "Codex")))))
        assertEquals("claude", defaultHarness(chat(null, null, emptyList())))
        val models = listOf(ChatChoice("opus", "Opus"), ChatChoice("sonnet", "Sonnet"))
        assertEquals("sonnet", defaultModel(chat("claude", "sonnet", harnesses, models), "claude"))
        assertEquals("opus", defaultModel(chat("claude", null, harnesses, models), "claude"))
        // Another harness's catalog (not yet re-selected) or a loading one never supplies the model.
        assertNull(defaultModel(chat("codex", "gpt", harnesses, models), "claude"))
        assertNull(defaultModel(chat("claude", "opus", harnesses, models, loading = true), "claude"))
    }

    @Test fun errorCodesReadAsUserText() {
        assertTrue(companionError(LocalError(code = "duplicate_name", message = "")).contains("already"))
        assertTrue(companionError(LocalError(code = "too_many_companions", message = "")).contains("8"))
        assertTrue(companionError(LocalError(code = "stale_revision", message = "")).contains("another device"))
        assertEquals("Choose a model for Pip's new brain.", brainSwitchError("invalid_params", "Pip"))
    }

    // ---- Session over a fake core ----

    private class Core : CompanionCore {
        override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
        override val operations = MutableStateFlow<OperationsQuery?>(null)
        val sent = mutableListOf<Event>()
        var handle: (Event) -> Unit = {}
        private val settled = mutableListOf<Operation>()
        override suspend fun query(selector: String) = views.value[selector] ?: error("missing_fixture")
        override suspend fun send(event: (Long, Long) -> Event) { val value = event(100, 200); sent += value; handle(value) }
        fun settle(id: String, state: String, code: String? = null) {
            settled += Operation(id, state, code?.let { LocalError(domain = "companion", code = it, message = "fixture") })
            operations.value = OperationsQuery(1, settled.size.toString(), OperationsView(settled.toList()), null)
        }
        fun companions(revision: Long, list: List<CompanionEntry>, active: String = list.firstOrNull()?.id.orEmpty(), created: CompanionCreated? = null) {
            val view = CompanionView(loaded = true, can_edit = true, revision = revision, active_id = active, companions = list,
                last_created = created, crew = CompanionCrew())
            views.value = views.value + (COMPANION_SELECTOR to CoreJson.encodeToJsonElement(CompanionQuery.serializer(), CompanionQuery(1, "$revision", view, null)))
        }
    }

    private val juniper = CompanionEntry("a", "Juniper", look = CompanionLook.`moss`)

    private fun fixture(test: suspend CoroutineScope.(Core, CompanionSession) -> Unit) = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val core = Core()
        core.companions(4, listOf(juniper))
        val session = CompanionSession(core, scope)
        try { withTimeout(5000) { scope.test(core, session) } } finally { scope.cancel() }
    }

    @Test fun createReturnsTheNewIdFromLastCreated() = fixture { core, session ->
        core.handle = { event ->
            if (event is EventCompanionCreate) {
                core.companions(5, listOf(juniper, CompanionEntry("b", event.name, look = CompanionLook.`cubby`)), active = "a",
                    created = CompanionCreated(event.intent_id, "b"))
                core.settle(event.intent_id, "succeeded")
            }
        }
        assertEquals("invalid_params", (session.create(CompanionDraft(name = "Pip")) as CompanionSave.Failed).code)
        assertTrue(core.sent.none { it is EventCompanionCreate })
        val result = session.create(CompanionDraft(name = "  Pip ", look = "cubby", shape = "heart", provider = "claude", model = "opus"))
        assertEquals(CompanionSave.Saved("b"), result)
        val sent = core.sent.filterIsInstance<EventCompanionCreate>().single()
        assertEquals("Pip", sent.name)
        assertEquals("heart", sent.shape)
        assertEquals("claude", sent.provider) // R1: always explicit
        assertEquals("opus", sent.model)
        assertEquals(5L, session.view.value?.revision)
    }

    @Test fun aNewCompanionThatCouldNotBeLimitedToItsWorkspacesIsReported() {
        val draft = CompanionDraft(name = "Pip", provider = "claude", model = "opus")
        for (failing in listOf(true, false)) fixture { core, session ->
            core.handle = { event ->
                when (event) {
                    is EventCompanionCreate -> {
                        core.companions(5, listOf(juniper, CompanionEntry("b", event.name)), active = "a", created = CompanionCreated(event.intent_id, "b"))
                        core.settle(event.intent_id, "succeeded")
                    }
                    is EventCompanionUpdate -> if (failing) core.settle(event.intent_id, "failed", "unavailable") else core.settle(event.intent_id, "succeeded")
                    is EventCompanionSetActive -> core.settle(event.intent_id, "succeeded")
                    else -> {}
                }
            }
            val result = session.createScoped(draft, listOf("w1"))
            val sent = core.sent.filterIsInstance<EventCompanionUpdate>().single()
            assertEquals("selected", sent.scope)
            assertEquals(listOf("w1"), sent.scope_workspace_ids)
            if (failing) assertEquals(COMPANION_SCOPE_NOT_SET, (result as CompanionSave.Failed).message)
            else assertEquals(CompanionSave.Saved("b"), result)
        }
    }

    @Test fun updateSendsOnlyChangesAndReportsFailures() = fixture { core, session ->
        core.handle = { event -> if (event is EventCompanionUpdate) core.settle(event.intent_id, "failed", "duplicate_name") }
        assertEquals(CompanionSave.Unchanged, session.update("a", CompanionPatch(name = "Juniper", look = "moss")))
        assertTrue(core.sent.none { it is EventCompanionUpdate })
        val failed = session.update("a", CompanionPatch(name = "Otto", look = "moss", color = "#0a84ff"))
        assertEquals("duplicate_name", (failed as CompanionSave.Failed).code)
        val sent = core.sent.filterIsInstance<EventCompanionUpdate>().single()
        assertEquals("Otto", sent.name)
        assertNull(sent.look)
        assertEquals("#0a84ff", sent.color)
        assertEquals("not_found", (session.update("gone", CompanionPatch(name = "X")) as CompanionSave.Failed).code)
    }

    @Test fun setActiveSkipsTheActiveCompanionAndDeleteSettles() = fixture { core, session ->
        core.handle = { event ->
            when (event) {
                is EventCompanionDelete -> core.settle(event.intent_id, "succeeded")
                is EventCompanionSetActive -> core.settle(event.intent_id, "succeeded")
                else -> Unit
            }
        }
        assertEquals(CompanionSave.Unchanged, session.setActive("a"))
        assertTrue(core.sent.none { it is EventCompanionSetActive })
        assertEquals(CompanionSave.Saved(), session.delete("a"))
        assertEquals("a", core.sent.filterIsInstance<EventCompanionDelete>().single().id)
    }

    @Test fun newConversationSendsTheIntentAndBusyReadsAsText() = fixture { core, session ->
        core.handle = { event -> if (event is EventCompanionNewConversation) core.settle(event.intent_id, "failed", "companion_busy") }
        val failed = session.newConversation("a") as CompanionSave.Failed
        assertEquals("companion_busy", failed.code)
        assertTrue(failed.message.contains("still working"))
        assertEquals("a", core.sent.filterIsInstance<EventCompanionNewConversation>().single().id)
        assertTrue(companionError(LocalError(code = "invalid_params", message = "")).contains("1 KB"))
    }

    @Test fun liveUpdatesFromTheCompanionsTopicReachTheView() = fixture { core, session ->
        assertEquals(listOf("a"), session.view.value?.companions?.map { it.id })
        // Another device created one: the core re-reads and announces the selector.
        core.companions(7, listOf(juniper, CompanionEntry("z", "Zed")))
        assertEquals(listOf("a", "z"), session.view.value?.companions?.map { it.id })
        assertEquals(7L, session.view.value?.revision)
    }

    @Test fun createOnHostWaitSettlesImmediatelyWhenHostIsUnsupportedOrFailed() {
        assertFalse(companionHostReadySettled(null))
        assertFalse(companionHostReadySettled(CompanionView(loaded = false, supported = true, error = null, crew = CompanionCrew())))

        val unsupported = CompanionView(loaded = false, supported = false, error = LocalError(code = "unsupported", message = ""), crew = CompanionCrew())
        assertTrue(companionHostReadySettled(unsupported))
        assertEquals(COMPANIONS_UPDATE_TEXT, companionHostUnavailableMessage(unsupported))

        // A stale error from an earlier read must keep waiting while a fresh read is still loading.
        val reloadingAfterError = CompanionView(loaded = false, loading = true, supported = true, error = LocalError(code = "offline", message = ""), crew = CompanionCrew())
        assertFalse(companionHostReadySettled(reloadingAfterError))

        val failed = CompanionView(loaded = false, loading = false, supported = true, error = LocalError(code = "offline", message = ""), crew = CompanionCrew())
        assertTrue(companionHostReadySettled(failed))
        assertEquals(companionError(failed.error), companionHostUnavailableMessage(failed))

        val ready = CompanionView(loaded = true, supported = true, crew = CompanionCrew())
        assertTrue(companionHostReadySettled(ready))
        assertNull(companionHostUnavailableMessage(ready))
    }
}
