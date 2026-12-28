package dev.verdeai.app

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.json.JsonElement
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** R2.3 (mockup section 6): the Companions tab, cards, the companion screen's data and @mention. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class CompanionR2Test {
    @get:Rule val compose = createComposeRule()

    private fun entry(id: String, name: String, needs: Long = 0, lead: Boolean = false, scope: CompanionScope = CompanionScope.`all`,
        ids: List<String> = emptyList()) = CompanionEntry(id, name, lead = lead, needs_you = needs, scope = scope, scope_workspace_ids = ids)
    private fun ws(id: String, label: String) = Workspace(id, label, "/$id", true, emptyList(), emptyList())
    private val workspaces = listOf(ws("w1", "verde"), ws("w2", "cloud"), ws("w3", "website"))

    @Test fun statusLinesFollowTheMockup() {
        assertEquals("Approve: run benchmark", companionStatusLine("run benchmark", listOf("verde"), "All workspaces"))
        assertEquals("Working in verde, cloud, website", companionStatusLine(null, listOf("verde", "cloud", "website", "verde"), "All workspaces"))
        assertEquals("Done: weekly notes summary", companionStatusLine(null, emptyList(), "All workspaces", "weekly notes summary"))
        assertEquals("Idle · website only", companionStatusLine(null, emptyList(),
            companionScopeText(entry("k", "Kai", scope = CompanionScope.`selected`, ids = listOf("w3")), workspaces)))
        assertEquals("↔ All workspaces", scopePillText(entry("a", "A")))
        assertEquals("↔ 2 workspaces", scopePillText(entry("a", "A", scope = CompanionScope.`selected`, ids = listOf("w1", "w2"))))
    }

    @Test fun budgetHasNoUiOnAndroid() {
        // R4: budget cards are neither shown nor counted.
        assertFalse(visibleCard(CompanionNeedsYouCard("budget")))
        assertTrue(visibleCard(CompanionNeedsYouCard("approval")))
        assertEquals(listOf("a"), inlineCards(listOf(CompanionNeedsYouCard("budget", "b"), CompanionNeedsYouCard("routine_proposal", "a")), "own").map { it.id })
    }

    @Test fun theCompanionsWorkspaceIsNeverAUserWorkspace() {
        val all = workspaces + ws(COMPANIONS_WORKSPACE_ID, "Companions")
        assertEquals(listOf("w1", "w2", "w3"), userWorkspaces(all).map { it.workspace_id })
        assertFalse(switcherWorkspaces(all).any { it.workspace_id == COMPANIONS_WORKSPACE_ID })
        val recent = all.mapIndexed { i, w -> w.copy(recency_rank = (all.size - i).toLong()) } // verde-companions is the most recent
        assertEquals("w3", mostRecentOpenWorkspace(recent)?.workspace_id)
    }

    @Test fun theComposerSelectionBecomesTheCompanionsBrain() {
        val e = CompanionEntry("a", "A", provider = "codex", model = "gpt", effort = "", speed = "")
        assertNull(brainPatch(e, ChatSelection(provider = "codex", model = "gpt")))
        assertEquals(CompanionPatch(effort = "high", speed = "fast"), brainPatch(e, ChatSelection(provider = "codex", model = "gpt", effort = "high", speed = "fast")))
        assertEquals(CompanionPatch(model = "gpt-mini"), brainPatch(e, ChatSelection(provider = "codex", model = "gpt-mini")))
        // "" is a picked Default; null is "nothing known" and leaves the saved effort alone.
        val high = e.copy(effort = "high")
        assertEquals(CompanionPatch(effort = ""), brainPatch(high, ChatSelection(provider = "codex", model = "gpt", effort = "")))
        assertNull(brainPatch(high, ChatSelection(provider = "codex", model = "gpt")))
        // Never clears provider or model.
        assertNull(brainPatch(e, ChatSelection(provider = null, model = null)))
        assertNull(brainPatch(e, ChatSelection(provider = "codex", model = "")))
    }

    @Test fun createDefaultsEffortAndSpeedFromTheComposerCatalog() {
        fun chat(provider: String, model: String, effort: String?, speed: String?, loading: Boolean = false) = ManageNewChat(workspace_id = "w",
            selection = ChatSelection(provider = provider, model = model, effort = effort, speed = speed),
            catalogs = ChatCatalogs(efforts = listOf(ChatChoice("low", "Low"), ChatChoice("high", "High")),
                speeds = listOf(ChatChoice("off", "Standard"), ChatChoice("fast", "Fast"))), loading = loading)
        assertEquals("high" to "fast", defaultEffortSpeed(chat("claude", "opus", "high", "fast"), "claude", "opus"))
        assertEquals("" to "", defaultEffortSpeed(chat("claude", "opus", "unknown", null), "claude", "opus"))
        assertNull(defaultEffortSpeed(chat("claude", "opus", "high", null), "codex", "gpt"))
        assertNull(defaultEffortSpeed(chat("claude", "sonnet", "high", null), "claude", "opus"))
        assertNull(defaultEffortSpeed(chat("claude", "opus", "high", null, loading = true), "claude", "opus"))
    }

    @Test fun cardsUseTheCrewIndexAndNeedsYouCards() {
        val view = CompanionView(loaded = true, can_edit = true, active_id = "a", crew = CompanionCrew(),
            companions = listOf(entry("a", "Juniper", lead = true), entry("b", "Otto", needs = 1), entry("c", "Kai"), entry("d", "Pip")))
        val index = CompanionCrewIndexView(loaded = true, crew = listOf(
            CompanionCrewEntry("a", "w1", "t1", "Fix CI", status = "running", updated_at_ms = 5),
            CompanionCrewEntry("a", "w2", "t2", "Relay test", status = "running", updated_at_ms = 4),
            CompanionCrewEntry("d", "w3", "t3", "weekly notes summary", status = "completed", updated_at_ms = 3)))
        val cards = CompanionNeedsYouView(loaded = true, cards = listOf(CompanionNeedsYouCard("approval", "x", "b", title = "run benchmark")))
        val snapshot = companionSnapshot(CompanionUiState(view = view), BrowseState())
        val result = companionCards(CompanionUiState(view = view), snapshot, workspaces, online = true, index, cards).associateBy { it.entry.id }
        assertEquals("Working in verde, cloud", result["a"]!!.status)
        assertEquals(CompanionState.Working, result["a"]!!.state)
        assertEquals("Approve: run benchmark", result["b"]!!.status)
        assertEquals(CompanionState.Waiting, result["b"]!!.state)
        assertEquals(1, result["b"]!!.needsYou)
        assertEquals("Idle · All workspaces", result["c"]!!.status)
        assertEquals("Done: weekly notes summary", result["d"]!!.status)
        assertEquals(CompanionState.Done, result["d"]!!.state)
        // Offline reads as blocked.
        assertEquals(CompanionState.Blocked, companionCards(CompanionUiState(view = view), snapshot, workspaces, online = false, index, cards)[2].state)
    }

    @Test fun crewRowsPreferTheIndexAndFallBackToTheActiveCrew() {
        val links = listOf(CompanionLink(link_id = "l", workspace_id = "w1", local_thread_id = "c1", title = "Old", status = "running"))
        assertEquals(listOf("c1"), crewRows(null, "a", links).map { it.threadId })
        val index = CompanionCrewIndexView(loaded = true, crew = listOf(CompanionCrewEntry("a", "w2", "t", "New", status = "blocked", attention = "needs_you")))
        val rows = crewRows(index, "a", links)
        assertEquals(listOf("t"), rows.map { it.threadId })
        assertEquals(ChildStatus.WaitingApproval, rows.single().status)
        assertEquals(listOf("verde" to 1), crewByWorkspace(crewRows(null, "a", links)) { id -> workspaces.first { it.workspace_id == id }.label }.map { it.first to it.second.size })
        assertEquals("a", companionStartedChat(index, "w2", "t"))
        assertNull(companionStartedChat(index, "w1", "t"))
    }

    @Test fun needsCardsAreTitledByKind() {
        assertEquals("Juniper wants a new workspace: cloud", needsCardTitle(CompanionNeedsYouCard("workspace_request"), "Juniper", "cloud"))
        assertEquals("Approve: run benchmark", needsCardTitle(CompanionNeedsYouCard("approval", title = "run benchmark"), "Otto", ""))
        assertEquals("Juniper proposes a routine: Weekly notes", needsCardTitle(CompanionNeedsYouCard("routine_proposal", title = "Weekly notes"), "Juniper", ""))
        assertEquals("Opened a chat", activityKindLabel("chat_opened"))
        assertEquals("Something new", activityKindLabel("something_new"))
    }

    @Test fun mentionOffersCompanionsAndSendingAsksThem() {
        val list = listOf(entry("a", "Juniper"), entry("b", "Otto"), entry("c", "Kai Blue"))
        assertEquals(listOf("Juniper"), companionMentionMatches(list, "ju").map { it.name })
        assertEquals(listOf("Kai Blue"), companionMentionMatches(list, "blu").map { it.name })
        assertEquals(3, companionMentionMatches(list, "").size)
        val accepted = acceptCompanionMention(TextFieldValue("hey @ju", TextRange(7)), "Juniper")!!
        assertEquals("hey @Juniper ", accepted.text)
        assertEquals("what's running in cloud?", companionAskText("@Juniper what's running in cloud?", "Juniper"))
        assertNull(companionAskText("no mention here", "Juniper"))
        assertNull(companionAskText("@Juniper ", "Juniper"))
    }

    @Test fun companionRouteEncodesItsId() {
        assertEquals("companion/a%20b", Routes.companion("a b"))
    }

    @Test fun panelsDecodeTheirSelectorsAndAskSendsTheEvent() = runBlocking {
        val core = object : CompanionCore {
            override val views = MutableStateFlow<Map<String, JsonElement>>(emptyMap())
            override val operations = MutableStateFlow<OperationsQuery?>(null)
            val sent = mutableListOf<Event>()
            override suspend fun query(selector: String) = views.value[selector] ?: error("missing")
            override suspend fun send(event: (Long, Long) -> Event) {
                val e = event(1, 2); sent += e
                if (e is EventCompanionAsk) operations.value = OperationsQuery(1, "1", OperationsView(listOf(Operation(e.intent_id, "succeeded", null))), null)
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        try {
            core.views.value = mapOf(
                COMPANION_SELECTOR to CoreJson.encodeToJsonElement(CompanionQuery.serializer(), CompanionQuery(1, "1",
                    CompanionView(loaded = true, can_edit = true, companions = listOf(entry("a", "Juniper")), crew = CompanionCrew()), null)),
                "companion_activity" to CoreJson.encodeToJsonElement(CompanionActivityQuery.serializer(), CompanionActivityQuery(1, "1",
                    CompanionActivityView(companion_id = "a", loaded = true, events = listOf(CompanionActivityEvent(ts_ms = 5, kind = "routine_run", summary = "Ran notes"))), null)))
            val session = CompanionSession(core, scope)
            assertEquals("Ran notes", session.activity.value?.events?.single()?.summary)
            assertEquals(CompanionSave.Saved(), session.ask("a", "what's up?", "w1", "t1"))
            val ask = core.sent.filterIsInstance<EventCompanionAsk>().single()
            assertEquals("a", ask.id); assertEquals("w1", ask.workspace_id); assertEquals("t1", ask.thread_id)
        } finally { scope.cancel() }
    }

    @Test fun companionsTabShowsCardsWithStatusBudgetAndNew() {
        val view = CompanionView(loaded = true, can_edit = true, active_id = "a", crew = CompanionCrew(),
            companions = listOf(entry("a", "Juniper", lead = true), entry("b", "Otto", needs = 1)))
        val state = CompanionUiState(view = view)
        var opened: String? = null
        var created = 0
        compose.setContent {
            VerdeTheme {
                CompanionsTabScreen(state, companionCards(state, companionSnapshot(state, BrowseState()), workspaces, online = true),
                    onOpen = { opened = it }, onNew = { created++ }, onSettings = {}, onRetry = {})
            }
        }
        compose.onNodeWithTag("companion-card-a").assertContentDescriptionEquals("Juniper, lead, Idle \u00b7 All workspaces").performClick()
        compose.onAllNodesWithText("8/20 today", substring = true).assertCountEquals(0)
        assertEquals("a", opened)
        compose.onNodeWithTag("companion-card-b").assertContentDescriptionContains("1 needs you", substring = true)
        compose.onNodeWithTag(COMPANION_NEW).performClick()
        assertEquals(1, created)
    }

    @Test fun bottomBarPutsCompanionsFirstWithItsBadge() {
        var tab: String? = null
        compose.setContent { VerdeTheme { CompanionsBottomBar(Routes.HOME, needsYou = 2, avatar = AvatarSpec()) { tab = it } } }
        compose.onNodeWithTag("bottom-tab-Companions").assertContentDescriptionEquals("Companions, 2 need you").performClick()
        assertEquals(Routes.COMPANIONS, tab)
        compose.onNodeWithTag("bottom-tab-Home").assertIsSelected()
        val lefts = listOf("Companions", "Home", "Workspaces", "Hosts").map { compose.onNodeWithTag("bottom-tab-$it").fetchSemanticsNode().boundsInRoot.left }
        assertEquals(lefts.sorted(), lefts)
    }

    private fun row(id: String, at: Long, role: String = "user", tool: ChatTool? = null) =
        ChatRow(id, role, kind = if (tool != null) "tool" else "message", body = "", created_at_ms = at, tool = tool)

    @Test fun inlineItemsGoUnderTheRowThatCausedThem() {
        val items = listOf<TranscriptItem>(TranscriptItem.Message(row("u1", 100)), TranscriptItem.Message(row("a1", 200, "assistant")),
            TranscriptItem.Message(row("u2", 300)), TranscriptItem.Approval(ChatApproval("t", "c", "Run", "")))
        val crew = TranscriptItem.Extra("crew") {}
        val early = TranscriptItem.Extra("early") {}
        val end = TranscriptItem.Extra("end") {}
        val merged = mergeInline(items, listOf(150L to crew, 50L to early, null to end))
        assertEquals(listOf("early", "r:u1", "crew", "r:a1", "r:u2", "end", "approval:t:c"), merged.map { it.key })
        // Same time keeps input order.
        val a = TranscriptItem.Extra("a") {}; val b = TranscriptItem.Extra("b") {}
        assertEquals(listOf("r:u1", "a", "b", "r:a1"), mergeInline(items.take(2), listOf(100L to a, 100L to b)).map { it.key })
    }

    @Test fun crewPillsUseTheChatOpenedTimeElseTheirOwn() {
        val r = CrewRow("k", "w1", "t1", "Fix CI", ChildStatus.Running, atMs = 900)
        val activity = CompanionActivityView("a", loaded = true, events = listOf(CompanionActivityEvent(ts_ms = 400, kind = "chat_opened", thread_id = "t1"),
            CompanionActivityEvent(ts_ms = 800, kind = "crew_result", thread_id = "t1")))
        assertEquals(400L, crewStartedAt(r, activity))
        assertEquals(900L, crewStartedAt(r, null))
        assertNull(crewStartedAt(r.copy(atMs = 0), null))
    }

    @Test fun rememberToolCallsBecomeChips() {
        val ok = ChatTool("c1", "mcp", "completed", title = "verde.remember", input = """{"text":"Prefers short summaries","topic":"style"}""",
            output = """{"companion_id":"a","memory_id":"0123456789abcdef","file":"topics/style"}""")
        val r = rememberedFrom(row("t", 5, "assistant", ok))!!
        assertEquals("Prefers short summaries", r.text)
        assertEquals("0123456789abcdef", r.memoryId)
        assertEquals("topics/style", r.file)
        assertNull(rememberedFrom(row("t", 5, "assistant", ok.copy(title = "bash"))))
        assertNull(rememberedFrom(row("t", 5, "assistant", ok.copy(status = "failed"))))
        assertNull(rememberedFrom(row("t", 5, "assistant", ok.copy(output = "{}"))))
        val group = TranscriptItem.ToolGroup(listOf(row("x", 1, "assistant", ok.copy(id = "x")), row("y", 2, "assistant", ok.copy(id = "y", title = "read"))), false)
        assertEquals(listOf("x"), rememberedIn(listOf(group)).map { it.rowId })
    }

    @Test fun inlineCardsSkipTheThreadsOwnApproval() {
        val cards = listOf(CompanionNeedsYouCard("approval", "1", thread_id = "own"), CompanionNeedsYouCard("approval", "2", thread_id = "crew"),
            CompanionNeedsYouCard("routine_proposal", "3"))
        assertEquals(listOf("2", "3"), inlineCards(cards, "own").map { it.id })
    }

    @Test fun askedChipsComeFromThisSessionAndTheCore() {
        var asked = askedAdding(emptyMap(), "w1", "t1", "a")
        asked = askedAdding(asked, "w1", "t1", "b")
        asked = askedAdding(asked, "w1", "t1", "a")
        assertEquals(listOf("b", "a"), askedFrom(asked, null, "w1", "t1"))
        assertEquals(listOf("c", "b", "a"), askedFrom(asked, CompanionAsked("i", "c", "w1", "t1"), "w1", "t1"))
        assertEquals(emptyList<String>(), askedFrom(asked, CompanionAsked("i", "c", "w2", "t9"), "w1", "t2"))
    }

    @Test fun editSheetPatchesBudgetRoutinesAndLead() {
        val e = entry("a", "A", lead = true)
        assertEquals(CompanionPatch(routinesFreely = true), CompanionPatch(routinesFreely = true, lead = true).against(e))
        assertEquals(CompanionPatch(lead = false), CompanionPatch(lead = false).against(e))
        assertNull(CompanionPatch(routinesFreely = false).against(e))
    }

    @Test fun rememberedChipUndoes() {
        var undone = 0
        compose.setContent {
            VerdeTheme { RememberedChip(Remembered("r", "Prefers tea", "memory", "0123456789abcdef", 1), undone = false, enabled = true) { undone++ } }
        }
        compose.onNodeWithText("Remembered: Prefers tea").assertExists()
        compose.onNodeWithContentDescription("Undo remembering Prefers tea").performClick()
        assertEquals(1, undone)
    }

    @Test fun setupNoteShowsWhileOnboardingIsPending() {
        val pending = CoreJson.decodeFromString(CompanionEntry.serializer(), """{"id":"a","name":"Pip","setup_state":"pending"}""")
        assertEquals("Setting up \u00b7 Pip is getting to know you", setupNote(pending))
        assertNull(setupNote(entry("b", "Otto")))
    }

    @Test fun selfToolsBecomeChips() {
        fun tool(title: String, input: String = "{}", status: String = "completed") = row(title, 9, "assistant", ChatTool(title, "mcp", status, title = title, input = input))
        assertEquals(SelfChip("verde.update_soul", "\u270f\ufe0f Updated personality", true, 9), selfChipFrom(tool("verde.update_soul")))
        assertEquals("\u270f\ufe0f Renamed to Juniper", selfChipFrom(tool("update_profile", """{"name":"Juniper"}"""))?.text)
        assertEquals("\u270f\ufe0f Updated its profile", selfChipFrom(tool("update_profile", """{"look":"leo"}"""))?.text)
        assertEquals("\u2713 Finished setting up", selfChipFrom(tool("finish_setup"))?.text)
        assertEquals(false, selfChipFrom(tool("set_autonomy", """{"level":"careful"}"""))?.memory)
        for (status in listOf("failed", "error", "running", "pending", "in_progress", "cancelled", "denied")) {
            assertNull(status, selfChipFrom(tool("update_soul", status = status)))
            assertNull(status, selfChipFrom(tool("set_autonomy", """{"level":"careful"}""", status)))
        }
        assertNull(selfChipFrom(tool("update_soulmate")))
        assertEquals("Pip asks to raise autonomy to autonomous", needsCardTitle(CompanionNeedsYouCard("self_change", title = "Raise autonomy to autonomous"), "Pip", ""))
        assertTrue(visibleCard(CompanionNeedsYouCard("self_change")))
    }
}
