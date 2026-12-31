package dev.verdeai.app

import android.os.Looper
import androidx.activity.OnBackPressedDispatcher
import androidx.activity.compose.LocalOnBackPressedDispatcherOwner
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.material3.Text
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.semantics.getOrNull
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
 * The companion is one full-size destination (`companion/{id}`), opened in the content area at every
 * width: the whole screen on a phone, the detail pane beside the list on a fold or a wide window;
 * never a sheet or a side pane. Every entry leads there: the list's avatar, a chat's top-bar avatar,
 * ⋯ > Companions, and a notification tap whether the app was warm, cold or in the background. Back
 * returns to exactly where it was opened from; tabs, draft and transcript survive a fold and a
 * rotation. Runs the real [VerdeApp] over a fake core.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w882dp-h900dp")
class CompanionDockNavigationTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val cores = CopyOnWriteArrayList<FakeCore>()
    private val core get() = cores.single()
    private lateinit var hosts: HostsModel
    private lateinit var back: OnBackPressedDispatcher
    private lateinit var shellView: android.view.View
    private val signals = FakeSignals()
    private val links = kotlinx.coroutines.flow.MutableStateFlow<ThreadLink?>(null)
    /** The app's width, changed to fold and unfold it (the window itself stays as configured). */
    private var width by androidx.compose.runtime.mutableStateOf<androidx.compose.ui.unit.Dp?>(null)

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        await { cores.all { it.freed } }
        compose.waitForIdle()
    }

    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); condition() }

    /** Advances Robolectric's main looper once past ComposerModel's draft-save debounce. */
    private fun flushDraftDebounce() {
        compose.runOnUiThread { shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(ComposerModel.DRAFT_DELAY_MS + 50L)) }
        compose.waitForIdle()
    }

    private fun exists(tag: String) = compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()

    /** The list header's avatar: the companion's one entry. */
    private val avatar = hasTestTag(COMPANION_HEADER) and hasAnyAncestor(hasTestTag(CHAT_LIST))

    private fun launch(
        restoration: StateRestorationTester? = null,
        savedHosts: List<SavedHost> = listOf(SavedHost(HOST, "Studio")),
        activeHost: String = savedHosts.first().id,
        activeCompanionId: String = ASTRA,
        requireFocusBeforeThread: Boolean = false,
        companionsByHost: Map<String, List<CompanionEntry>>? = null,
        catalogByHost: Map<String, Triple<String, String, String>> = emptyMap(),
        question: ChatQuestionCard? = null,
        history: List<ChatQuestionCard> = emptyList(),
        toolRows: List<ChatRow> = emptyList(),
        crewByHost: Map<String, CompanionLink> = emptyMap(),
        offlineHosts: Set<String> = emptySet(),
    ) {
        val store = Store()
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(savedHosts, activeHost))
        lateinit var browse: BrowseModel
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                    HostsModel::class.java -> HostsModel(store, signals, ViewCache(Store())) { saved ->
                        val initial = companionsByHost?.get(saved.id) ?: if (saved.id == activeHost) {
                            listOf(
                                if (activeCompanionId == JUNIPER) CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS)
                                else CompanionEntry(ASTRA, "Astra", thread_id = ASTRA_THREAD, workspace_id = COMPANIONS_WS),
                            )
                        } else emptyList()
                        val cat = catalogByHost[saved.id]
                        val fake = FakeCore(
                            saved,
                            activeCompanionId = initial.firstOrNull { it.id == activeCompanionId }?.id ?: initial.firstOrNull()?.id.orEmpty(),
                            requireFocusBeforeThread = requireFocusBeforeThread,
                            initialCompanions = initial,
                            question = question, history = history, toolRows = toolRows,
                            defaultProvider = cat?.first ?: "codex",
                            defaultModel = cat?.second ?: "gpt-5",
                            defaultModelLabel = cat?.third ?: "GPT-5",
                            crewLink = crewByHost[saved.id],
                            runtimeId = if (saved.id == "richetech") RICHETECH_RUNTIME else null,
                            offline = saved.id in offlineHosts,
                        ).also(cores::add)
                        CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), fake)
                    }
                    else -> BrowseModel(hosts, ViewCache(Store()), signals)
                } as T
            })
            hosts = provider[HostsModel::class.java]
            browse = provider[BrowseModel::class.java]
        }
        val push = PushControls(kotlinx.coroutines.flow.MutableStateFlow(PushUiState()), {}, {}, { true }, links) { consumed ->
            if (links.value == consumed) links.value = null
        }
        val app: @androidx.compose.runtime.Composable () -> Unit = {
            back = LocalOnBackPressedDispatcherOwner.current!!.onBackPressedDispatcher
            shellView = androidx.compose.ui.platform.LocalView.current
            androidx.compose.foundation.layout.Box(width?.let { Modifier.requiredWidth(it) } ?: Modifier) {
                VerdeApp(hosts, browse, UiClock(now = { NOW }, ticking = false), push = push)
            }
        }
        if (restoration != null) restoration.setContent(app) else compose.setContent(app)
        await { compose.onAllNodes(avatar).fetchSemanticsNodes().isNotEmpty() }
    }

    /** The full-size companion screen showing [name], in the shell's content area (never a sheet or side pane). */
    private fun assertFullSizeCompanion(name: String = "Astra") {
        await { exists(COMPANION_SCREEN) && compose.onAllNodes(hasText(name, substring = true) and hasAnyAncestor(hasTestTag(COMPANION_SCREEN)))
            .fetchSemanticsNodes().isNotEmpty() }
        assertFalse(exists(COMPANION_SHEET))
        assertFalse(exists(COMPANION_PANE))
        assertFalse(exists(SHELL_MOSS))
        // It fills the content area: the whole window on a phone, the detail pane beside the list.
        val screen = compose.onNodeWithTag(COMPANION_SCREEN).fetchSemanticsNode().boundsInRoot
        val content = compose.onNodeWithTag(SHELL_CONTENT).fetchSemanticsNode().boundsInRoot
        assertEquals(content.width, screen.width, 1f)
        assertTrue(screen.height >= content.height * .9f)
    }

    private fun backPress() {
        compose.runOnUiThread { back.onBackPressed() }
        compose.waitForIdle()
    }

    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    @Config(sdk = [35], qualifiers = "w412dp-h870dp-night-xhdpi")
    @Test fun questionDetailsOpenTheCompanionAndOneAnswerClearsBothLists() {
        val card = ChatQuestionCard("decision", COMPANIONS_WS, JUNIPER_THREAD, "turn", "Preview audience", "open",
            listOf(ChatQuestion("answer", "Private crew blocker", "text")),
            ask = "Who should receive the first preview?", why = "I need the audience to prepare the invitations.",
            companion_id = JUNIPER, companion_name = "Juniper", companion_thread_id = JUNIPER_THREAD,
            actions = listOf("snooze", "dismiss", "delegate"))
        launch(activeCompanionId = JUNIPER, question = card)
        await { compose.onAllNodesWithText(card.title).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Private crew blocker").assertDoesNotExist()
        compose.onNodeWithText(card.ask!!).assertExists()
        compose.onNodeWithText(card.why!!).assertExists()
        compose.onNodeWithText("View details").performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithTag("companion-tab-Needs").performClick()
        compose.onNodeWithText("Let Juniper decide").assertExists()
        compose.onNodeWithText("Your answer").performTextInput("The design team")
        compose.onNodeWithText("View details").performClick()
        compose.onNodeWithTag("companion-tab-Chat").assertIsSelected()
        compose.onNodeWithTag("companion-tab-Needs").performClick()
        compose.onNodeWithText("The design team").assertExists()
        compose.onNodeWithText("Submit").performClick()
        await { compose.onAllNodesWithText("Nothing needs you right now.").fetchSemanticsNodes().isNotEmpty() }
        backPress()
        compose.onNodeWithText(card.title).assertDoesNotExist()
        val answer = core.events.filterIsInstance<EventQuestionAnswer>().single()
        assertEquals(listOf(QuestionResponse("answer", emptyList(), text = "The design team")), answer.answers)
        assertTrue(core.events.filterIsInstance<EventFocus>().all { it.thread_id == null || it.thread_id == JUNIPER_THREAD })
    }

    private fun needsQuestion(id: String, title: String) = ChatQuestionCard(id, COMPANIONS_WS, JUNIPER_THREAD, "turn", title, "open",
        listOf(ChatQuestion("answer", "Your call?", "text")), companion_id = JUNIPER, companion_name = "Juniper", companion_thread_id = JUNIPER_THREAD)

    private fun openInboxFromCompanion() {
        launch(activeCompanionId = JUNIPER, question = needsQuestion("q", "Preview audience"))
        val button = hasTestTag(NEEDS_YOU_BUTTON)
        await { compose.onAllNodes(button and hasContentDescription("Needs you, 1")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        if (exists(SHELL_SIDEBAR)) {
            // Beside the list the list has the one button; collapsing it moves the button to the open chat.
            compose.onAllNodes(button).assertCountEquals(1)
            compose.onAllNodesWithTag(SIDEBAR_TOGGLE).onFirst().performClick()
            compose.waitForIdle()
        }
        compose.onNode(button and hasAnyAncestor(hasTestTag(COMPANION_SCREEN))).performClick()
        await { exists(NEEDS_YOU_SCREEN) }
        compose.onNode(hasText("Preview audience") and hasAnyAncestor(hasTestTag(NEEDS_YOU_SCREEN))).assertExists()
        assertTrue(core.events.none { it is EventQuestionAnswer })
        assertTrue(core.events.any { it is EventCompanionNeedsYouRefresh && it.id == null })
        assertTrue(core.events.none { it is EventCompanionNeedsYouRefresh && it.id != null })
        backPress()
        assertFullSizeCompanion("Juniper")
        assertTrue(core.events.none { it is EventQuestionAnswer })
    }

    @Test @Config(qualifiers = "w412dp-h870dp") fun needsYouIsReachableInsideAChatOnAPhone() = openInboxFromCompanion()
    @Test @Config(qualifiers = "w882dp-h900dp") fun needsYouIsReachableInsideAChatOnATabletWithTheListClosed() = openInboxFromCompanion()

    @Test @Config(qualifiers = "w882dp-h900dp") fun aNewQuestionIsAnnouncedOnceAndAnswerOpensItsCard() {
        launch(activeCompanionId = JUNIPER, history = listOf(needsQuestion("done", "Old").copy(status = "resolved")))
        val inbox = hosts.pairing(HOST)!!.questions
        await { inbox.feed.value.loaded }
        compose.waitForIdle()
        assertFalse(exists(QUESTION_CUE))
        fun ask(card: ChatQuestionCard) {
            compose.runOnUiThread { core.question = card; inbox.reload() }
            await { inbox.forms.value.any { it.card.id == card.id } }
            compose.waitForIdle()
        }
        ask(needsQuestion("quiet", "Hush").copy(quiet = true))
        assertFalse(exists(QUESTION_CUE))
        ask(needsQuestion("q", "Preview audience"))
        await { exists(QUESTION_CUE) }
        compose.onNodeWithText("Juniper asks: Preview audience").assertExists()
        compose.onNodeWithText("Answer").performClick()
        await { exists(NEEDS_YOU_SCREEN) }
        compose.onNode(hasText("Preview audience") and hasAnyAncestor(hasTestTag(NEEDS_YOU_SCREEN))).assertExists()
        assertFalse(exists(QUESTION_CUE))
        backPress()
        assertFalse(exists(QUESTION_CUE))
        assertTrue(core.events.none { it is EventQuestionAnswer })
    }

    @Test fun answeredDecisionsNeverBecomeAFooterAsJuniperReplies() {
        val anchored = ChatQuestionCard("answered", COMPANIONS_WS, JUNIPER_THREAD, "old", "Loaded decision", "resolved",
            listOf(ChatQuestion("answer", "Continue?", "text")), answers = listOf(QuestionResponse("answer", emptyList(), text = "Yes")),
            companion_id = JUNIPER, context_message_id = "rich-assistant")
        val older = (1..4).map { anchored.copy(id = "old-$it", title = "Older decision $it", context_message_id = "off-page-$it") }
        launch(activeCompanionId = JUNIPER, history = older + anchored)
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        // The loaded answer proves the thread history reached the actual reverse-layout transcript.
        val loaded = "✓ Loaded decision · Answered: Yes"
        await { compose.onAllNodesWithText(loaded).fetchSemanticsNodes().isNotEmpty() }
        repeat(3) { index ->
            val prompt = "Ordinary message $index"
            compose.onNodeWithTag(COMPOSER_FIELD).performTextInput(prompt)
            flushDraftDebounce()
            await { core.events.any { it is EventDraftSet && it.text == prompt } }
            compose.onNodeWithTag(COMPOSER_SEND).performClick()
            await {
                val sent = compose.onAllNodesWithText(prompt, substring = true).fetchSemanticsNodes()
                    .firstOrNull { it.boundsInRoot.height > 0 } ?: return@await false
                core.events.count { it is EventSend } == index + 1 &&
                    compose.onAllNodesWithText("Reply from Juniper on Studio", substring = true).fetchSemanticsNodes()
                        .any { it.boundsInRoot.top >= sent.boundsInRoot.bottom && it.boundsInRoot.height > 0 }
            }
            compose.onAllNodesWithText("Older decision", substring = true).assertCountEquals(0)
            val sentTop = compose.onNodeWithText(prompt, substring = true).fetchSemanticsNode().boundsInRoot.top
            assertTrue(compose.onAllNodesWithText(loaded).fetchSemanticsNodes().all { it.boundsInRoot.bottom <= sentTop })
        }
    }

    @Test fun theAvatarOpensTheFullSizeCompanionInTheDetailPaneOfAnUnfoldedFold() {
        launch()
        // No Companions row, no sidebar dock: the avatar is the entry.
        assertFalse(exists(DRAWER_COMPANIONS))
        assertFalse(exists(COMPANION_DOCK))
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion()
        // The list stays on the left.
        assertTrue(exists(SHELL_SIDEBAR))
        assertTrue(compose.onAllNodes(hasTestTag(CHAT_LIST) and hasAnyAncestor(hasTestTag(SHELL_SIDEBAR))).fetchSemanticsNodes().isNotEmpty())
        // Back returns to where it was opened from: the empty detail beside the list.
        backPress()
        await { !exists(COMPANION_SCREEN) }
        assertTrue(exists(CHAT_LIST))
    }

    @Test @Config(qualifiers = "w360dp-h780dp")
    fun onAPhoneTheAvatarOpensAFullScreenCompanionAndBackReturnsToTheList() {
        launch()
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion()
        // One pane: the companion replaces the list, with its own Back.
        assertFalse(exists(CHAT_LIST))
        compose.onAllNodes(hasContentDescription("Back") and hasAnyAncestor(hasTestTag(COMPANION_SCREEN))).assertCountEquals(1)
        backPress()
        await { exists(CHAT_LIST) && !exists(COMPANION_SCREEN) }
    }

    @Test @Config(qualifiers = "w1400dp-h900dp")
    fun aWideWindowUsesTheSameDetailPane() {
        launch()
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion()
        assertTrue(exists(SHELL_SIDEBAR))
        assertTrue(exists(CHAT_LIST))
    }

    @Test @Config(qualifiers = "w412dp-h900dp")
    fun fromAnOpenChatTheAvatarOpensTheCompanionAndBackReturnsToThatChat() {
        launch()
        await { compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().isNotEmpty() }
        val row = compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().first()
        val rowTag = row.config[androidx.compose.ui.semantics.SemanticsProperties.TestTag]
        compose.onNodeWithTag(rowTag).performClick()
        await { !exists(CHAT_LIST) && exists(COMPANION_HEADER) }
        val chatTitle = compose.onAllNodes(hasTestTag(COMPANION_HEADER)).fetchSemanticsNodes().size
        assertEquals(1, chatTitle)
        compose.onNodeWithTag(COMPANION_HEADER).performClick()
        assertFullSizeCompanion()
        backPress()
        // The chat is back, as it was (its top bar again carries the avatar); not the list.
        await { !exists(COMPANION_SCREEN) && exists(COMPANION_HEADER) }
        assertFalse(exists(CHAT_LIST))
    }

    private val twoHostCompanions = mapOf(
        HOST to listOf(
            CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS),
            CompanionEntry(ASTRA, "Astra", thread_id = ASTRA_THREAD, workspace_id = COMPANIONS_WS),
        ),
    )

    @Test fun favoriteOpensDirectlyOnCoverAndPinnedRowSurvivesUnfold() {
        val restoration = StateRestorationTester(compose)
        width = 412.dp
        launch(restoration, companionsByHost = twoHostCompanions)
        await { compose.onAllNodes(avatar and hasContentDescription("Astra", substring = true)).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(LIST_MORE).performClick()
        compose.onNodeWithText("Companions").performClick()
        await { exists(COMPANIONS_TAB_SCREEN) }
        compose.onNodeWithContentDescription("Quick access").performClick()
        compose.onNodeWithContentDescription("Make Juniper on Studio favorite").performClick()
        compose.onNodeWithContentDescription("Pin Astra on Studio").performClick()
        compose.onNodeWithText("Save").performClick()
        backPress()
        compose.onNode(avatar and hasContentDescription("Favorite", substring = true)).performClick()
        assertFullSizeCompanion("Juniper")
        width = null
        restoration.emulateSavedInstanceStateRestore()
        await { exists("companion-pins") }
        compose.onNode(avatar).assertDoesNotExist()
        compose.onNodeWithContentDescription("Open Astra on Studio").performClick()
        assertFullSizeCompanion("Astra")
        compose.onNodeWithContentDescription("Open Juniper on Studio").performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithContentDescription("All companions").performClick()
        await { exists(COMPANIONS_TAB_SCREEN) }
    }

    @Test fun moreCompanionsOpensTheFullSizeRosterAndANameOpensItsChat() {
        launch(companionsByHost = twoHostCompanions)
        compose.onNodeWithTag(LIST_MORE).performClick()
        compose.onNodeWithText("Companions").performClick()
        await { exists(COMPANIONS_TAB_SCREEN) }
        assertFalse(exists(COMPANION_SHEET))
        compose.onNodeWithContentDescription("Juniper", substring = true).performClick()
        assertFullSizeCompanion("Juniper")
    }

    // ---- Notification taps: warm, cold and from the background ----

    private val astraPush = ThreadLink(HOST, COMPANIONS_WS, "th_astra", ASTRA)

    @Test fun aNotificationWithTheAppWarmOpensTheFullSizeCompanion() {
        launch()
        links.value = astraPush
        assertFullSizeCompanion()
        assertNull(links.value)
        backPress()
        await { !exists(COMPANION_SCREEN) && exists(CHAT_LIST) }
    }

    @Test fun aColdStartFromANotificationOpensTheFullSizeCompanion() {
        links.value = astraPush
        launch()
        assertFullSizeCompanion()
    }

    @Test fun aNotificationTappedFromTheBackgroundOpensTheFullSizeCompanion() {
        launch()
        signals.foreground.value = false
        compose.waitForIdle()
        links.value = astraPush
        signals.foreground.value = true
        assertFullSizeCompanion()
    }

    @Test fun aNotificationForACompanionsOwnChatOpensItsCompanionNotAPlainChat() {
        launch(companionsByHost = twoHostCompanions)
        // An older push without the companion id, for Juniper's own conversation.
        links.value = ThreadLink(HOST, COMPANIONS_WS, "th_juniper")
        assertFullSizeCompanion("Juniper")
    }

    // ---- Fold, unfold and rotation ----

    @Test fun tabsSurviveFoldUnfoldAndRotation() {
        val restoration = StateRestorationTester(compose)
        launch(restoration)
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion()
        compose.onNodeWithTag("companion-tab-Needs").performClick()
        compose.onNodeWithTag("companion-tab-Needs").assertIsSelected()
        // Fold (the window narrows to a phone's), with the activity recreated.
        width = 412.dp
        restoration.emulateSavedInstanceStateRestore()
        assertFullSizeCompanion()
        compose.onNodeWithTag("companion-tab-Needs").assertIsSelected()
        // Unfold again, and rotate.
        width = null
        restoration.emulateSavedInstanceStateRestore()
        assertFullSizeCompanion()
        compose.onNodeWithTag("companion-tab-Needs").assertIsSelected()
    }

    // ---- "Using skill" chips ----

    private fun skillRow(id: String, vararg uses: ChatSkillUse) = ChatRow(id = id, role = "system", kind = "tool", body = "cat SKILL.md",
        tool = ChatTool(id = "call-$id", kind = "execute", title = "Ran command", status = "completed"), skill_uses = uses.toList())
    private val council = ChatSkillUse("game-council", "/h/skills/game-council/SKILL.md", open = "file")

    private fun openFirstChat() {
        await { compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().isNotEmpty() }
        val tag = compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().first().config[androidx.compose.ui.semantics.SemanticsProperties.TestTag]
        compose.onNodeWithTag(tag).performClick()
        await { compose.onAllNodesWithContentDescription("Open skill game-council").fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun aSkillChipOpensTheViewerWhichSurvivesFoldingAndGoesBackToTheChat() {
        val restoration = StateRestorationTester(compose)
        launch(restoration, toolRows = listOf(skillRow("s1"), skillRow("s2", council)))
        openFirstChat()
        compose.onNodeWithContentDescription("Open skill game-council").performClick()
        await { compose.onAllNodesWithText(SKILL_TEXT).fetchSemanticsNodes().isNotEmpty() }
        assertEquals("call-s2", core.events.filterIsInstance<EventSkillOpen>().single().tool_call_id)
        width = 412.dp
        restoration.emulateSavedInstanceStateRestore()
        await { compose.onAllNodesWithText(SKILL_TEXT).fetchSemanticsNodes().isNotEmpty() }
        width = null
        restoration.emulateSavedInstanceStateRestore()
        await { compose.onAllNodesWithText(SKILL_TEXT).fetchSemanticsNodes().isNotEmpty() }
        backPress()
        await { compose.onAllNodesWithContentDescription("Open skill game-council").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText(SKILL_TEXT).assertDoesNotExist()
    }

    @Test fun aSkillReplyAfterLeavingOpensNothing() {
        launch(toolRows = listOf(skillRow("s1", council)))
        core.holdSkill = true
        openFirstChat()
        compose.onNodeWithContentDescription("Open skill game-council").performClick()
        await { exists("file-loading") && core.events.any { it is EventSkillOpen } }
        backPress()
        await { !exists("file-loading") && core.events.any { it is EventSkillClose } }
        core.answerSkill()
        compose.runOnIdle { signals.network.value = NetworkState(true, "net-2") }
        compose.waitForIdle()
        compose.onNodeWithText(SKILL_TEXT).assertDoesNotExist()
        compose.onNodeWithContentDescription("Open skill game-council").assertExists()
    }

    @Test fun aCompanionsOwnSkillOpensInItsSkillsTab() {
        launch(toolRows = listOf(skillRow("s1", ChatSkillUse("deploy", "/p/deploy/SKILL.md", ASTRA, "companion")),
            skillRow("s2", ChatSkillUse("private-notes", companion_id = JUNIPER, open = "none"))))
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion()
        await { compose.onAllNodesWithContentDescription("Open skill deploy").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Using skill: private-notes").assertHasNoClickAction()
        compose.onNodeWithContentDescription("Open skill deploy").performClick()
        await { compose.onAllNodesWithText("Own deploy text").fetchSemanticsNodes().isNotEmpty() }
        assertTrue(exists("companion-skill-detail"))
        assertEquals(listOf(ASTRA to "deploy"), core.events.filterIsInstance<EventCompanionSkillOpen>().map { it.id to it.name }.distinct())
        assertTrue(core.events.none { it is EventSkillOpen })
        // Coming back to the chat and the tab later opens nothing by itself.
        compose.onNodeWithTag("companion-tab-Chat").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("companion-tab-Chat").assertIsSelected()
    }

    @Test fun theDraftAndTranscriptSurviveFoldUnfoldAndRotation() {
        val restoration = StateRestorationTester(compose)
        launch(restoration)
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion()
        await { exists(COMPOSER_FIELD) && compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("half a thought for Astra")
        flushDraftDebounce()
        await { core.events.any { it is EventDraftSet && it.text == "half a thought for Astra" } }
        for (w in listOf(412.dp, null, 360.dp, null)) {
            width = w
            restoration.emulateSavedInstanceStateRestore()
            assertFullSizeCompanion()
            await { exists(COMPOSER_FIELD) && compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("half a thought for Astra")
        }
    }

    private fun hasTestTagPrefix(prefix: String) = SemanticsMatcher("TestTag starts with $prefix") { node ->
        node.config.getOrNull(androidx.compose.ui.semantics.SemanticsProperties.TestTag)?.startsWith(prefix) == true
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun nameIsOneKeyboardTargetAndEnterOpensTheChat() {
        val taps = mutableListOf<String>()
        val talk = BubbleTalk(TalkState.Idle, 0f, false, null, start = { taps += "talk"; true }, move = {}, release = {}, cancel = {},
            stopSpeaking = {}, clearError = {})
        val live = BubbleLive(false, { 0f }) { taps += "live" }
        val state = CompanionDockState("Astra", AvatarSpec("moss"), CompanionState.Idle, 0, false, BubbleChip(null) {}, talk, live,
            opened = false, onToggle = { taps += "toggle" }, onOpenChat = { taps += "chat" })
        compose.setContent {
            VerdeTheme {
                Column(Modifier.requiredWidth(300.dp)) {
                    androidx.compose.material3.Button({}, Modifier.testTag("before")) { Text("Before") }
                    CompanionDock(state)
                }
            }
        }
        // Avatar and name are one node; the name isn't a second target.
        compose.onAllNodesWithText("Astra").assertCountEquals(0)
        compose.onNodeWithTag("before").performSemanticsAction(SemanticsActions.RequestFocus) { it() }
        compose.onRoot().performKeyInput { pressKey(Key.Tab) }
        compose.onNodeWithContentDescription("Astra, nothing needs you").assertIsFocused()
        compose.onRoot().performKeyInput { pressKey(Key.Enter) }
        // Talk and Live keep their own actions.
        compose.onNodeWithContentDescription("Talk to Astra").performClick()
        compose.onNodeWithContentDescription("Start live voice").performClick()
        assertEquals(listOf("chat", "talk", "live"), taps)
    }

    private class FakeSignals : AppSignals {
        override val foreground = kotlinx.coroutines.flow.MutableStateFlow(true)
        override val network = kotlinx.coroutines.flow.MutableStateFlow(NetworkState(true, "net-1"))
    }

    private class Store : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    // ---- Blocker regression: sidebar icon vs notification convergence, send/reply, offline recovery, multi-host header ----

    @Test fun sidebarAvatarOpensWorkingJuniperWithoutWakingHangAndSendsReplyOnAllDevicesFold() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("sls", "SLS")),
            activeHost = "lightning",
            activeCompanionId = JUNIPER,
            requireFocusBeforeThread = true,
        )
        val lightning = cores.first { it.saved.id == "lightning" }
        val sls = cores.first { it.saved.id == "sls" }

        // Multi-host header: visible "All devices" label, accessible dropdown name, Collapse moved into ⋯ in 300dp sidebar, aligned 16dp inset.
        await { exists(DEVICE_CHIP) && exists(WORKSPACE_CHIP) }
        compose.onNodeWithText("All devices", useUnmergedTree = true).assertExists()
        compose.onNodeWithContentDescription("Devices: All devices").assertExists()
        assertFalse(exists(LIST_COLLAPSE))
        val deviceLeft = compose.onNodeWithTag(DEVICE_CHIP).fetchSemanticsNode().boundsInRoot.left
        val wsLeft = compose.onNodeWithTag(WORKSPACE_CHIP).fetchSemanticsNode().boundsInRoot.left
        assertEquals(deviceLeft, wsLeft, 1f)

        // Tap Juniper's sidebar icon: opens full-size CompanionScreen (never popup/sheet, never hangs on "Waking Juniper…"),
        // focuses Juniper's thread on Lightning, renders transcript + composer, sends message and receives reply.
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await {
            lightning.events.any { it is EventFocus && it.workspace_id == COMPANIONS_WS && it.thread_id == JUNIPER_THREAD } &&
                exists(COMPOSER_FIELD) &&
                compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onAllNodesWithText("Waking Juniper", substring = true).assertCountEquals(0)

        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("Ping Juniper from sidebar")
        flushDraftDebounce()
        await { lightning.events.any { it is EventDraftSet && it.text == "Ping Juniper from sidebar" } }
        compose.onNodeWithTag(COMPOSER_SEND).performClick()
        await {
            lightning.events.any { it is EventSend && it.workspace_id == COMPANIONS_WS && it.thread_id == JUNIPER_THREAD } &&
                compose.onAllNodesWithText("Ping Juniper from sidebar", substring = true).fetchSemanticsNodes().isNotEmpty() &&
                compose.onAllNodesWithText("Reply from Juniper on Lightning", substring = true).fetchSemanticsNodes().isNotEmpty()
        }
        // SLS never received Juniper's focus or send.
        assertFalse(sls.events.any { it is EventSend })

        // Control: notification tap for Juniper converges on the exact same full-size screen and conversation.
        backPress()
        await { !exists(COMPANION_SCREEN) }
        links.value = ThreadLink("lightning", COMPANIONS_WS, JUNIPER_THREAD, JUNIPER)
        assertFullSizeCompanion("Juniper")
        await { compose.onAllNodesWithText("Reply from Juniper on Lightning", substring = true).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun offlineCompanionShowsReachabilityRetryAndPreservesDraft() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning")),
            activeHost = "lightning",
            activeCompanionId = JUNIPER,
            requireFocusBeforeThread = true,
        )
        val lightning = cores.single()
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await { exists(COMPOSER_FIELD) && compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().isNotEmpty() }

        // Type a draft, then drop the host offline/unreachable.
        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("Keep this draft while offline")
        flushDraftDebounce()
        await { lightning.events.any { it is EventDraftSet && it.text == "Keep this draft while offline" } }

        lightning.offline = true
        signals.network.value = NetworkState(false, "net-offline")
        await { compose.onAllNodesWithText("Can't reach Lightning", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("Keep this draft while offline")
        compose.onAllNodesWithText("Waking Juniper", substring = true).assertCountEquals(0)

        // Tap Retry in the companion screen once Lightning is reachable again: recovers and draft is still intact.
        lightning.offline = false
        compose.onNode(hasText("Retry") and hasAnyAncestor(hasTestTag(COMPANION_SCREEN))).performClick()
        signals.network.value = NetworkState(true, "net-2")
        await { lightning.events.any { it is EventRetryConnection } }
        await { compose.onAllNodesWithText("Can't reach Lightning", substring = true).fetchSemanticsNodes().isEmpty() }
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("Keep this draft while offline")
    }

    // ---- Follow-up: top-right ellipsis "New companion" & discoverable Live two-way voice ----

    @Test fun ellipsisNewCompanionCancelKeepsJuniperAndDraftAndCreateOpensNewCompanion() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning")),
            activeHost = "lightning",
            activeCompanionId = JUNIPER,
            requireFocusBeforeThread = true,
        )
        val lightning = cores.single()
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await { exists(COMPOSER_FIELD) && compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().isNotEmpty() }

        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("Draft for Juniper")
        flushDraftDebounce()
        await { lightning.events.any { it is EventDraftSet && it.text == "Draft for Juniper" } }

        // Top-right ellipsis: "New companion" replaces "New conversation".
        compose.onNodeWithContentDescription("More for Juniper").performClick()
        compose.onAllNodesWithText("New conversation").assertCountEquals(0)
        compose.onNodeWithTag("companion-menu-new").assertExists().performClick()

        // Opens actual companion creation UI; Cancel returns to Juniper with draft intact.
        await { exists(COMPANION_SETTINGS) && exists("companion-new-name") }
        compose.onNodeWithTag("companion-create-cancel").performScrollTo().assertIsDisplayed()
            .performSemanticsAction(SemanticsActions.OnClick) { it() }
        await { !exists(COMPANION_SETTINGS) }
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("Draft for Juniper")
        assertFalse(lightning.events.any { it is EventCompanionCreate })

        // Reopen New companion, name it "Nova", create it -> opens Nova's full-size screen.
        compose.onNodeWithContentDescription("More for Juniper").performClick()
        compose.onNodeWithTag("companion-menu-new").performClick()
        await { exists("companion-new-name") }
        compose.onNodeWithTag("companion-new-name").performScrollTo().assertIsDisplayed()
            .performSemanticsAction(SemanticsActions.SetText) { it(androidx.compose.ui.text.AnnotatedString("Nova")) }
        await { compose.onAllNodes(hasTestTag("companion-create") and isEnabled() and hasText("Meet Nova")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("companion-create").performScrollTo().assertIsDisplayed()
            .performSemanticsAction(SemanticsActions.OnClick) { it() }

        await { lightning.events.any { it is EventCompanionCreate && it.name == "Nova" } }
        await { !exists(COMPANION_SETTINGS) }
        assertFullSizeCompanion("Nova")
    }

    @Test fun liveVoiceButtonPureStatesCoverReadyConnectingActiveAndUnavailable() {
        assertEquals(LiveButtonState.Ready, companionLiveButtonState(LiveUi(), false, liveSupported = true, online = true, isActive = true))
        assertEquals(LiveButtonState.Connecting, companionLiveButtonState(LiveUi(), liveStarting = true, liveSupported = true, online = true, isActive = true))
        assertEquals(LiveButtonState.Connecting, companionLiveButtonState(LiveUi(phase = LivePhase.Connecting), false, liveSupported = true, online = true, isActive = true))
        assertEquals(LiveButtonState.Active, companionLiveButtonState(LiveUi(phase = LivePhase.Live), false, liveSupported = true, online = true, isActive = true))
        assertEquals(LiveButtonState.Offline, companionLiveButtonState(LiveUi(), false, liveSupported = true, online = false, isActive = true))
        assertEquals(LiveButtonState.Unsupported, companionLiveButtonState(LiveUi(), false, liveSupported = false, online = true, isActive = true))
        assertEquals(LiveButtonState.Switching, companionLiveButtonState(LiveUi(), false, liveSupported = true, online = true, isActive = false))

        assertEquals("Live", companionLiveButtonLabel(LiveButtonState.Ready))
        assertEquals("Connecting…", companionLiveButtonLabel(LiveButtonState.Connecting))
        assertEquals("End live", companionLiveButtonLabel(LiveButtonState.Active))
        assertEquals("Start live voice chat with Juniper", companionLiveButtonDescription(LiveButtonState.Ready, "Juniper", "Lightning"))
        assertEquals("End live voice chat with Juniper", companionLiveButtonDescription(LiveButtonState.Active, "Juniper", "Lightning"))
        assertEquals("Live voice unavailable: Lightning is offline", companionLiveButtonDescription(LiveButtonState.Offline, "Juniper", "Lightning"))
        assertEquals("Live voice unavailable: update verde on Lightning", companionLiveButtonDescription(LiveButtonState.Unsupported, "Juniper", "Lightning"))
    }

    private fun companionFrames() = listOf("companion-tabs", COMPOSER_FIELD).map {
        compose.onNodeWithTag(it).fetchSemanticsNode().boundsInRoot
    }

    private fun assertFloatingCall(before: List<androidx.compose.ui.geometry.Rect>) {
        compose.waitForIdle()
        assertEquals(before, companionFrames())
        val pill = compose.onNodeWithTag(LIVE_PILL).fetchSemanticsNode().boundsInRoot
        assertTrue(pill.top >= before.first().bottom && pill.bottom <= before.last().top)
    }

    @Test fun liveVoiceButtonStartEndPermissionAndUnavailableStatesOnFold() {
        val app = androidx.test.core.app.ApplicationProvider.getApplicationContext<android.app.Application>()
        val shadowApp = shadowOf(app)
        shadowApp.denyPermissions(android.Manifest.permission.RECORD_AUDIO)

        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("sls", "SLS")),
            activeHost = "lightning",
            activeCompanionId = JUNIPER,
            requireFocusBeforeThread = true,
        )
        val lightning = cores.first { it.saved.id == "lightning" }
        val sls = cores.first { it.saved.id == "sls" }
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await { exists(COMPANION_LIVE_BUTTON) && exists(COMPOSER_FIELD) }

        // Distinct from dictation mic: discoverable "Live" pill in companion header.
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON)
            .assertIsEnabled()
            .assertContentDescriptionEquals("Start live voice chat with Juniper")
            .assert(hasText("Live"))

        // Without mic permission: tapping Live opens rationale dialog; dismissing shows permission notice.
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).performClick()
        await { compose.onAllNodesWithText("Talk to your companion").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).assert(hasText("Connecting…"))
        compose.onNodeWithText("Not now").performClick()
        await { compose.onAllNodesWithText("Allow microphone access to start live voice.").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).assert(hasText("Live"))

        // Grant mic permission: tapping Live starts a session wired to Juniper on Lightning (not SLS), then tapping again ends it.
        shadowApp.grantPermissions(android.Manifest.permission.RECORD_AUDIO)
        val beforeCall = companionFrames()
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).performClick()
        await {
            lightning.events.any { it is EventVoiceSessionCreate && it.companion_id == JUNIPER } &&
                compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and hasText("Connecting…")).fetchSemanticsNodes().isNotEmpty()
        }
        assertFalse(sls.events.any { it is EventVoiceSessionCreate })
        assertFloatingCall(beforeCall)
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).performClick()
        await { compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and hasText("Live")).fetchSemanticsNodes().isNotEmpty() }

        // Unavailable state 1: host offline disables Live with clear explanation.
        lightning.offline = true
        signals.network.value = NetworkState(false, "net-offline")
        await {
            compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and isNotEnabled()).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).assertContentDescriptionEquals("Live voice unavailable: Lightning is offline")

        // Recover online, then unavailable state 2: host doesn't support live voice.
        lightning.offline = false
        signals.network.value = NetworkState(true, "net-back")
        await { compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and isEnabled()).fetchSemanticsNodes().isNotEmpty() }
        lightning.voiceSupported = false
        signals.network.value = NetworkState(true, "net-refresh-voice")
        await {
            compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and isNotEnabled()).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).assertContentDescriptionEquals("Live voice unavailable: update verde on Lightning")
    }

    @Test @Config(qualifiers = "w360dp-h780dp")
    fun liveVoiceButtonStartEndAndPermissionStatesOnPhone() {
        val app = androidx.test.core.app.ApplicationProvider.getApplicationContext<android.app.Application>()
        val shadowApp = shadowOf(app)
        shadowApp.denyPermissions(android.Manifest.permission.RECORD_AUDIO)

        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning")),
            activeHost = "lightning",
            activeCompanionId = JUNIPER,
            requireFocusBeforeThread = true,
        )
        val lightning = cores.single()
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await { exists(COMPANION_LIVE_BUTTON) && exists(COMPOSER_FIELD) }
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).assertIsEnabled().assert(hasText("Live"))

        // Permission rationale then cancel.
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).performClick()
        await { compose.onAllNodesWithText("Talk to your companion").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Not now").performClick()
        await { compose.onAllNodesWithText("Allow microphone access to start live voice.").fetchSemanticsNodes().isNotEmpty() }

        // Granted permission -> start -> end on phone width.
        shadowApp.grantPermissions(android.Manifest.permission.RECORD_AUDIO)
        val beforeCall = companionFrames()
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).performClick()
        await { lightning.events.any { it is EventVoiceSessionCreate && it.companion_id == JUNIPER } }
        assertFloatingCall(beforeCall)
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).assert(hasText("Connecting…")).performClick()
        await { compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and hasText("Live")).fetchSemanticsNodes().isNotEmpty() }

        // Unavailable states on phone width: host offline, then host unsupported.
        lightning.offline = true
        signals.network.value = NetworkState(false, "net-phone-offline")
        await { compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and isNotEnabled()).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).assertContentDescriptionEquals("Live voice unavailable: Lightning is offline")

        lightning.offline = false
        signals.network.value = NetworkState(true, "net-phone-back")
        await { compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and isEnabled()).fetchSemanticsNodes().isNotEmpty() }
        lightning.voiceSupported = false
        signals.network.value = NetworkState(true, "net-phone-unsupported")
        await { compose.onAllNodes(hasTestTag(COMPANION_LIVE_BUTTON) and isNotEnabled()).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(COMPANION_LIVE_BUTTON).assertContentDescriptionEquals("Live voice unavailable: update verde on Lightning")
    }

    // ---- Follow-up: full-width sidebar collapse, upper-left split-panel Show/Hide sidebar ----

    @Test fun foldSidebarCollapseReclaimsFullWidthAndPreservesStateInOrdinaryAndCompanionChats() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning")),
            activeHost = "lightning",
            activeCompanionId = JUNIPER,
        )
        // Open an ordinary chat from the docked sidebar.
        await { compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().isNotEmpty() }
        val rowTag = compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().first()
            .config[androidx.compose.ui.semantics.SemanticsProperties.TestTag]
        compose.onNodeWithTag(rowTag).performClick()
        await { exists(COMPOSER_FIELD) && compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().isNotEmpty() }

        // Expanded on Fold: Hide sidebar sits at upper left (>= 48dp), no Back on first detail, row selected in sidebar.
        compose.onNodeWithTag(SHELL_SIDEBAR).assertExists()
        compose.onNodeWithTag(SHELL_RAIL).assertDoesNotExist()
        compose.onNodeWithTag(SIDEBAR_TOGGLE).assertContentDescriptionEquals("Hide sidebar")
            .assertTouchWidthIsEqualTo(48.dp).assertTouchHeightIsEqualTo(48.dp)
        compose.onNodeWithContentDescription("Back").assertDoesNotExist()
        compose.onNodeWithTag(rowTag).assertIsSelected()

        // Enter draft, set composer text selection, and capture transcript item position before collapsing.
        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("Ordinary chat draft")
        flushDraftDebounce()
        compose.onNodeWithTag(COMPOSER_FIELD).performSemanticsAction(SemanticsActions.SetSelection) { it(0, 8, false) }
        compose.waitForIdle()
        val selectionBefore = compose.onNodeWithTag(COMPOSER_FIELD).fetchSemanticsNode()
            .config.getOrNull(androidx.compose.ui.semantics.SemanticsProperties.TextSelectionRange)
        assertEquals(androidx.compose.ui.text.TextRange(0, 8), selectionBefore)
        val transcriptBefore = compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().first().boundsInRoot.top

        // Collapse sidebar: reclaims entire 882dp width, removes rail/divider/+, keeps Show sidebar at upper left.
        compose.onNodeWithTag(SIDEBAR_TOGGLE).performClick()
        compose.waitForIdle()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_RAIL).assertDoesNotExist()
        compose.onNodeWithContentDescription("Expand sidebar").assertDoesNotExist()
        compose.onNodeWithTag(SHELL_CONTENT).assertWidthIsEqualTo(882.dp)
        compose.onNodeWithTag(SIDEBAR_TOGGLE).assertContentDescriptionEquals("Show sidebar")
            .assertTouchWidthIsEqualTo(48.dp).assertTouchHeightIsEqualTo(48.dp)
        // Draft, composer selection, and transcript scroll stay intact.
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("Ordinary chat draft")
        assertEquals(
            androidx.compose.ui.text.TextRange(0, 8),
            compose.onNodeWithTag(COMPOSER_FIELD).fetchSemanticsNode()
                .config.getOrNull(androidx.compose.ui.semantics.SemanticsProperties.TextSelectionRange),
        )
        val transcriptAfter = compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().first().boundsInRoot.top
        assertEquals(transcriptBefore, transcriptAfter, 24f)

        // Re-expanding restores the sidebar, selected row highlight, and Hide sidebar icon.
        compose.onNodeWithContentDescription("Show sidebar").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertExists()
        compose.onNodeWithTag(rowTag).assertIsSelected()
        compose.onNodeWithTag(SIDEBAR_TOGGLE).assertContentDescriptionEquals("Hide sidebar")
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("Ordinary chat draft")

        // Now open Juniper (companion chat) over the ordinary chat so BOTH Hide/Show sidebar AND Back are shown.
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await { exists(COMPOSER_FIELD) && compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().isNotEmpty() }
        val toggleBounds = compose.onNodeWithTag(SIDEBAR_TOGGLE).assertContentDescriptionEquals("Hide sidebar")
            .assertTouchWidthIsEqualTo(48.dp).assertTouchHeightIsEqualTo(48.dp)
            .fetchSemanticsNode().boundsInRoot
        val backBounds = compose.onNodeWithContentDescription("Back")
            .assertTouchWidthIsEqualTo(48.dp).assertTouchHeightIsEqualTo(48.dp)
            .fetchSemanticsNode().boundsInRoot
        assertTrue("Sidebar toggle must sit to the left of Back", toggleBounds.right <= backBounds.left + 1f)

        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("Juniper kept draft")
        flushDraftDebounce()
        compose.onNodeWithTag(COMPOSER_FIELD).performSemanticsAction(SemanticsActions.SetSelection) { it(0, 7, false) }
        compose.waitForIdle()

        // Collapse sidebar inside companion chat: full 882dp reclaimed, no rail, Show sidebar distinct from Back, draft+selection kept.
        compose.onNodeWithTag(SIDEBAR_TOGGLE).performClick()
        compose.waitForIdle()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_RAIL).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_CONTENT).assertWidthIsEqualTo(882.dp)
        compose.onNodeWithTag(SIDEBAR_TOGGLE).assertContentDescriptionEquals("Show sidebar")
        compose.onNodeWithContentDescription("Back").assertExists()
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("Juniper kept draft")
        assertEquals(
            androidx.compose.ui.text.TextRange(0, 7),
            compose.onNodeWithTag(COMPOSER_FIELD).fetchSemanticsNode()
                .config.getOrNull(androidx.compose.ui.semantics.SemanticsProperties.TextSelectionRange),
        )

        // Show sidebar again, verify New chat in sidebar is reachable, then Back returns to ordinary chat.
        compose.onNodeWithTag(SIDEBAR_TOGGLE).performClick()
        compose.waitForIdle()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertExists()
        compose.onNodeWithTag(LIST_NEW_CHAT).assertExists()
        compose.onNodeWithTag(SIDEBAR_TOGGLE).assertContentDescriptionEquals("Hide sidebar")
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("Juniper kept draft")

        compose.onNodeWithContentDescription("Back").performClick()
        await { !exists(COMPANION_SCREEN) && exists(COMPOSER_FIELD) }
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("Ordinary chat draft")

        // Collapse again in ordinary chat and verify New chat is directly reachable via Chat actions (⋯) > New chat.
        compose.onNodeWithTag(SIDEBAR_TOGGLE).performClick()
        compose.waitForIdle()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertDoesNotExist()
        compose.onNodeWithContentDescription("Chat actions").performClick()
        compose.onNodeWithText("New chat").assertExists().performClick()
        await { compose.onAllNodesWithText("New chat", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(SIDEBAR_TOGGLE).assertContentDescriptionEquals("Show sidebar")
    }

    @Test @Config(qualifiers = "w360dp-h780dp")
    fun phoneOrdinaryAndCompanionChatsShowBackAndNeverSidebarToggleOrRail() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning")),
            activeHost = "lightning",
            activeCompanionId = JUNIPER,
        )
        // Ordinary chat on phone: Back shown, no sidebar toggle or rail.
        await { compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().isNotEmpty() }
        val rowTag = compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().first()
            .config[androidx.compose.ui.semantics.SemanticsProperties.TestTag]
        compose.onNodeWithTag(rowTag).performClick()
        await { !exists(CHAT_LIST) && exists(COMPOSER_FIELD) }
        compose.onNodeWithContentDescription("Back").assertExists()
        compose.onNodeWithTag(SIDEBAR_TOGGLE).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_RAIL).assertDoesNotExist()
        compose.onNodeWithContentDescription("Show sidebar").assertDoesNotExist()
        compose.onNodeWithContentDescription("Hide sidebar").assertDoesNotExist()

        // Companion chat on phone: Back shown, no sidebar toggle or rail.
        compose.onNodeWithTag(COMPANION_HEADER).performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithContentDescription("Back").assertExists()
        compose.onNodeWithTag(SIDEBAR_TOGGLE).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_RAIL).assertDoesNotExist()
        compose.onNodeWithContentDescription("Back").performClick()
        await { !exists(COMPANION_SCREEN) && exists(COMPOSER_FIELD) }
    }

    // ---- The companion's icon in a chat's header and in its own chat's header ----

    private val headerDir = java.io.File("build/reports/companion-icon-left")

    /** The whole window as drawn now, kept in the build tree for a reviewer. */
    private fun shot(name: String): android.graphics.Bitmap {
        val view = shellView.rootView
        val bitmap = android.graphics.Bitmap.createBitmap(view.width, view.height, android.graphics.Bitmap.Config.ARGB_8888)
        compose.runOnUiThread { view.draw(android.graphics.Canvas(bitmap)) }
        headerDir.apply { mkdirs() }.resolve("$name.png").outputStream().use { bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }
        return bitmap
    }

    private fun openChatForHeader(hideSidebar: Boolean) {
        launch(savedHosts = listOf(SavedHost("lightning", "Lightning")), activeHost = "lightning", activeCompanionId = JUNIPER)
        await { compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().isNotEmpty() }
        compose.onAllNodes(hasTestTagPrefix("list-row-")).onFirst().performClick()
        await { exists(COMPOSER_FIELD) && compose.onAllNodesWithText(TRANSCRIPT_TEXT, substring = true).fetchSemanticsNodes().isNotEmpty() }
        if (hideSidebar) { compose.onNodeWithTag(SIDEBAR_TOGGLE).performClick(); compose.waitForIdle() }
        await { exists(COMPANION_HEADER) }
    }

    /** Still avatars and rings, so two shots of the icon can be compared pixel by pixel. */
    private fun stillAvatars() = android.provider.Settings.Global.putFloat(
        androidx.test.core.app.ApplicationProvider.getApplicationContext<android.content.Context>().contentResolver,
        android.provider.Settings.Global.ANIMATOR_DURATION_SCALE, 0f)

    /** Out of 255: only the antialiased seam between the ring and the disc, where the bar's own colour shows. */
    private val SAME_ICON = 12

    /** The largest difference of any colour channel between [a] and [b] inside the round icon filling [area]. */
    private fun difference(a: android.graphics.Bitmap, b: android.graphics.Bitmap, area: androidx.compose.ui.geometry.Rect): Int {
        var most = 0
        for (y in area.top.toInt() until area.bottom.toInt()) for (x in area.left.toInt() until area.right.toInt()) {
            // The bars behind the icon may differ, so its antialiased edge is left out.
            if ((androidx.compose.ui.geometry.Offset(x + .5f, y + .5f) - area.center).getDistance() > area.width / 2 - 2) continue
            val p = a.getPixel(x, y); val q = b.getPixel(x, y)
            for (shift in listOf(0, 8, 16)) most = maxOf(most, kotlin.math.abs((p shr shift and 255) - (q shr shift and 255)))
        }
        return most
    }

    /**
     * Taps the companion in a chat's header and comes back, looking at the icon all the way: it has the
     * same place, size and look in both headers and in every frame of the change between them.
     */
    private fun iconStaysPut(name: String, hideSidebar: Boolean) {
        stillAvatars()
        openChatForHeader(hideSidebar)
        val chat = shot("$name-chat")
        val button = compose.onNodeWithTag(COMPANION_HEADER).fetchSemanticsNode().boundsInRoot
        val inset = (button.width - 40 * compose.density.density) / 2
        val icon = button.deflate(inset)
        val phone = name.startsWith("phone")
        // On a phone Find is in the menu, so the Needs-you button never costs the title or the name its room.
        assertEquals(!phone, compose.onAllNodesWithContentDescription("Find in chat").fetchSemanticsNodes().isNotEmpty())
        fun room(what: String, node: SemanticsNodeInteraction) =
            assertTrue("$name: room for the $what", node.fetchSemanticsNode().boundsInRoot.width > 24 * compose.density.density)
        if (phone) room("title", compose.onAllNodesWithText("Chat fixture").onFirst())
        val title = compose.onNodeWithText("Agents").fetchSemanticsNode().boundsInRoot
        assertTrue("Agents stays on the right", title.left > button.right)

        fun frames(prefix: String, change: () -> Unit, there: () -> Boolean) {
            compose.mainClock.autoAdvance = false
            change()
            var frame = 0
            var arrived = false
            var middle = false
            repeat(60) {
                shadowOf(Looper.getMainLooper()).idle()
                compose.mainClock.advanceTimeByFrame()
                arrived = arrived || there()
                // Until both are drawn there is nothing to compare.
                if (arrived) {
                    val both = exists(COMPANION_HEADER) && exists(COMPANION_SCREEN)
                    middle = middle || both
                    val now = shot(if (both && frame++ == 8) "$name-$prefix-midway" else "$name-frame")
                    val moved = difference(chat, now, icon)
                    assertTrue("$name $prefix frame $it: the icon changed by $moved", moved <= SAME_ICON)
                }
            }
            assertTrue("$name $prefix: caught mid-change", middle)
            compose.mainClock.autoAdvance = true
            compose.waitForIdle()
        }
        frames("open", { compose.onNodeWithTag(COMPANION_HEADER).performSemanticsAction(SemanticsActions.OnClick) { it() } }) { exists(COMPANION_SCREEN) }
        assertFullSizeCompanion("Juniper")
        // At the largest text the Live button alone leaves the name no more than "…" here, with or without Needs you.
        if (name == "phone-360") room("name", compose.onNode(hasText("Juniper") and hasAnyAncestor(hasTestTag("companion-switcher-trigger")), useUnmergedTree = true))
        val own = shot("$name-companion")
        val face = compose.onNodeWithTag(COMPANION_HEADER_FACE, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
        assertEquals(icon.left, face.left, .5f)
        assertEquals(icon.top, face.top, .5f)
        assertEquals(icon.width, face.width, .5f)
        assertEquals(icon.height, face.height, .5f)
        assertTrue("$name: the same icon", difference(chat, own, icon) <= SAME_ICON)
        frames("back", { compose.runOnUiThread { back.onBackPressed() } }) { exists(COMPANION_HEADER) }
        await { !exists(COMPANION_SCREEN) && exists(COMPANION_HEADER) }
        assertEquals(button, compose.onNodeWithTag(COMPANION_HEADER).fetchSemanticsNode().boundsInRoot)
        headerDir.resolve("$name-frame.png").delete()
    }

    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    @Test @Config(qualifiers = "w360dp-h780dp-night-xhdpi")
    fun theIconStaysPutOnAPhone() = iconStaysPut("phone-360", false)

    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    @Test @Config(qualifiers = "w720dp-h800dp-night-xhdpi")
    fun theIconStaysPutOnAnUnfoldedFold() = iconStaysPut("fold-720", true)

    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    @Test @Config(qualifiers = "w1280dp-h800dp-night-xhdpi")
    fun theIconStaysPutOnATablet() = iconStaysPut("tablet-1280", true)

    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    @Test @Config(qualifiers = "w360dp-h780dp-night-xhdpi")
    fun theIconStaysPutAtTheLargestText() {
        org.robolectric.RuntimeEnvironment.setFontScale(2f)
        iconStaysPut("phone-360-largest-text", false)
    }

    /** With the list open beside the chat its avatar is the companion's one entry; the chat's header has none, and no gap. */
    @Test fun besideTheListAChatsHeaderHasNoCompanionAndNoGap() {
        launch(savedHosts = listOf(SavedHost("lightning", "Lightning")), activeHost = "lightning", activeCompanionId = JUNIPER)
        await { compose.onAllNodes(hasTestTagPrefix("list-row-")).fetchSemanticsNodes().isNotEmpty() }
        compose.onAllNodes(hasTestTagPrefix("list-row-")).onFirst().performClick()
        val chatTitle = hasText("Chat fixture") and !hasAnyAncestor(hasTestTag(CHAT_LIST))
        await { exists(COMPOSER_FIELD) && compose.onAllNodes(chatTitle).fetchSemanticsNodes().isNotEmpty() }
        compose.onAllNodesWithTag(COMPANION_HEADER).assertCountEquals(1)
        compose.onNode(avatar).assertExists()
        val toggle = compose.onNodeWithTag(SIDEBAR_TOGGLE).fetchSemanticsNode().boundsInRoot
        val title = compose.onNode(chatTitle).fetchSemanticsNode().boundsInRoot
        assertEquals(toggle.right + 8 * compose.density.density, title.left, 1f)
    }

    // ---- Unified multi-daemon companion roster (0 / 1 / 2+, duplicate names, send/reply & draft isolation) ----

    @Test fun zeroCompanionsAcrossTwoHostsOpensEmptyCreateFlowFromSidebar() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("sls", "SLS")),
            activeHost = "sls",
            companionsByHost = mapOf("lightning" to emptyList(), "sls" to emptyList()),
        )
        compose.onNode(avatar).performClick()
        await { exists(COMPANIONS_TAB_SCREEN) && exists("companions-create-card") }
    }

    @Test fun singleCompanionOnNonActiveHostOpensDirectlyFromSidebar() {
        // Active host SLS has 0 companions; Lightning has 1 companion ("Juniper").
        // Sidebar counts companions (1), NOT devices (2), and opens Lightning's Juniper directly!
        launch(
            savedHosts = listOf(SavedHost("sls", "SLS"), SavedHost("lightning", "Lightning")),
            activeHost = "sls",
            companionsByHost = mapOf(
                "sls" to emptyList(),
                "lightning" to listOf(CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS)),
            ),
        )
        await { compose.onAllNodes(hasContentDescription("Juniper", substring = true) and avatar).fetchSemanticsNodes().isNotEmpty() }
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await { compose.onAllNodesWithTag("companion-home-host").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("companion-home-host").assertTextEquals("Lightning")
    }

    @Test fun twoCompanionsOnSameHostOpenCurrentDirectlyAndSwitchViaChevron() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning")),
            activeHost = "lightning",
            companionsByHost = mapOf(
                "lightning" to listOf(
                    CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS),
                    CompanionEntry(ASTRA, "Astra", thread_id = ASTRA_THREAD, workspace_id = COMPANIONS_WS),
                ),
            ),
        )
        await { compose.onAllNodes(hasContentDescription("Astra", substring = true) and avatar).fetchSemanticsNodes().isNotEmpty() }
        // Tapping the avatar opens the current companion's chat directly.
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Astra")

        // Back to sidebar: tapping the chevron beside the avatar opens the switcher dropdown.
        backPress()
        await { exists(SIDEBAR_COMPANION_SWITCHER) }
        compose.onNodeWithTag(SIDEBAR_COMPANION_SWITCHER).performClick()
        compose.onNodeWithTag("companion-switcher-menu").assertExists()
        compose.onNodeWithTag("companion-switcher-item-lightning-$ASTRA").assertExists()
        compose.onNodeWithTag("companion-switcher-settings").assertExists()
        compose.onNodeWithTag("companion-switcher-add").assertExists()
        compose.onNodeWithTag("companion-switcher-item-lightning-$JUNIPER").assertExists().performClick()
        assertFullSizeCompanion("Juniper")
    }

    @Test fun identicalNamesAcrossTwoHostsShowHomeDeviceNamesIsolateDraftsAndRouteSendReplyToSelectedHome() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("sls", "SLS")),
            activeHost = "lightning",
            companionsByHost = mapOf(
                "lightning" to listOf(CompanionEntry("cmp_shared", "Juniper", thread_id = "th_lightning", workspace_id = COMPANIONS_WS)),
                "sls" to listOf(CompanionEntry("cmp_shared", "Juniper", thread_id = "th_sls", workspace_id = COMPANIONS_WS)),
            ),
        )
        val lightningCore = cores.first { it.saved.id == "lightning" }
        val slsCore = cores.first { it.saved.id == "sls" }

        // Tapping the sidebar avatar opens Lightning's Juniper directly.
        await { compose.onAllNodes(hasContentDescription("Juniper", substring = true) and avatar).fetchSemanticsNodes().isNotEmpty() }
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithTag("companion-home-host").assertTextEquals("Lightning")

        // Send a message on Lightning and verify actual send/reply hits Lightning ONLY.
        await { exists(COMPOSER_FIELD) }
        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("Hello Lightning")
        flushDraftDebounce()
        compose.onNodeWithTag(COMPOSER_SEND).performClick()
        await { compose.onAllNodesWithText("Reply from Juniper on Lightning", substring = true).fetchSemanticsNodes().isNotEmpty() }
        assertTrue(lightningCore.events.any { it is EventSend && it.thread_id == "th_lightning" })
        assertFalse(slsCore.events.any { it is EventSend })

        // Leave an unsent draft on Lightning before switching to SLS's identically named Juniper via the sidebar chevron.
        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("Draft only for Lightning")
        flushDraftDebounce()

        backPress()
        await { exists(SIDEBAR_COMPANION_SWITCHER) }
        compose.onNodeWithTag(SIDEBAR_COMPANION_SWITCHER).performClick()
        compose.onNodeWithTag("companion-switcher-item-sls-cmp_shared").performClick()
        assertFullSizeCompanion("Juniper")
        await { compose.onAllNodes(hasTestTag("companion-home-host") and hasText("SLS")).fetchSemanticsNodes().isNotEmpty() }
        await { exists(COMPOSER_FIELD) }
        // Draft isolation: Lightning's draft must NOT appear in SLS's composer.
        assertTrue(compose.onAllNodes(hasTestTag(COMPOSER_FIELD) and hasText("Draft only for Lightning", substring = true)).fetchSemanticsNodes().isEmpty())

        // Send on SLS and verify it routes strictly to SLS.
        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("Hello SLS")
        flushDraftDebounce()
        compose.onNodeWithTag(COMPOSER_SEND).performClick()
        await { compose.onAllNodesWithText("Reply from Juniper on SLS", substring = true).fetchSemanticsNodes().isNotEmpty() }
        assertTrue(slsCore.events.any { it is EventSend && it.thread_id == "th_sls" })

        // Switch back to Lightning's Juniper via the sidebar chevron and confirm its isolated draft survived intact!
        backPress()
        await { exists(SIDEBAR_COMPANION_SWITCHER) }
        compose.onNodeWithTag(SIDEBAR_COMPANION_SWITCHER).performClick()
        compose.onNodeWithTag("companion-switcher-item-lightning-cmp_shared").performClick()
        assertFullSizeCompanion("Juniper")
        await { compose.onAllNodes(hasTestTag(COMPOSER_FIELD) and hasText("Draft only for Lightning", substring = true)).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test @Config(qualifiers = "w360dp-h780dp")
    fun phoneTwoHostsNotificationStillOpensTargetCompanionDirectlyBypassingList() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("sls", "SLS")),
            activeHost = "lightning",
            companionsByHost = mapOf(
                "lightning" to listOf(CompanionEntry("cmp_l", "Juniper", thread_id = "th_l", workspace_id = COMPANIONS_WS)),
                "sls" to listOf(CompanionEntry("cmp_s", "Sage", thread_id = "th_s", workspace_id = COMPANIONS_WS)),
            ),
        )
        await { compose.onAllNodes(hasContentDescription("Juniper", substring = true) and avatar).fetchSemanticsNodes().isNotEmpty() }
        // Select SLS and deliver a push targeted at SLS's Sage -> opens Sage directly without showing list.
        hosts.select("sls")
        links.value = ThreadLink("sls", COMPANIONS_WS, "th_s", "cmp_s")
        assertFullSizeCompanion("Sage")
        assertFalse(exists(COMPANIONS_TAB_SCREEN))
    }

    @Test fun sidebarAvatarRetainsJuniperAcrossRichetechThreadSwitchAndOpensOnHomeWithoutRerouting() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("richetech", "Richetech")),
            activeHost = "lightning",
            companionsByHost = mapOf(
                "lightning" to listOf(CompanionEntry(JUNIPER, "Juniper", look = CompanionLook.moss, thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS)),
                "richetech" to emptyList(),
            ),
        )
        val lightning = cores.first { it.saved.id == "lightning" }
        val richetech = cores.first { it.saved.id == "richetech" }
        await { compose.onAllNodes(hasContentDescription("Juniper", substring = true) and avatar).fetchSemanticsNodes().isNotEmpty() }

        // Open a regular thread on Richetech (which has 0 companions).
        val richetechRowTag = "list-row-richetech/fixture-ws/layout-thread"
        await { exists(richetechRowTag) }
        compose.onNodeWithTag(richetechRowTag).performClick()
        await { hosts.state.value.active == "richetech" && exists(COMPOSER_FIELD) }

        // Sidebar avatar MUST retain Juniper (never turn into yellow Cubby placeholder, no picker with 1 companion).
        compose.onNode(hasContentDescription("Juniper", substring = true) and avatar).assertExists()
        assertTrue(compose.onAllNodes(hasContentDescription("Cubby", substring = true) and avatar).fetchSemanticsNodes().isEmpty())

        // Tapping Juniper opens Juniper directly on Lightning without popping or rerouting Richetech's thread.
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await { compose.onAllNodes(hasTestTag("companion-home-host") and hasText("Lightning")).fetchSemanticsNodes().isNotEmpty() }
        assertTrue(lightning.events.any { it is EventFocus && it.thread_id == JUNIPER_THREAD })
        assertFalse(richetech.events.any { it is EventFocus && it.thread_id == JUNIPER_THREAD })

        // Back returns to the Richetech thread on Richetech, and sidebar avatar still retains Juniper.
        backPress()
        await { !exists(COMPANION_SCREEN) && hosts.state.value.active == "richetech" && exists(COMPOSER_FIELD) }
        compose.onNode(hasContentDescription("Juniper", substring = true) and avatar).assertExists()
    }

    // ---- Crew chats on another machine ----

    /** Juniper on Lightning with one crew chat; Richetech is saved under an id that isn't its runtime id. */
    private fun launchWithCrew(host: CompanionLinkHost?, richetechPaired: Boolean = true, richetechOffline: Boolean = false): Pair<FakeCore, FakeCore?> {
        launch(
            savedHosts = listOfNotNull(SavedHost("lightning", "Lightning"), SavedHost("richetech", "Richetech").takeIf { richetechPaired }),
            activeHost = "lightning", activeCompanionId = JUNIPER,
            companionsByHost = mapOf("lightning" to listOf(CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS)),
                "richetech" to emptyList()),
            crewByHost = mapOf("lightning" to CompanionLink(host = host, link_id = "l1", workspace_id = CREW_WS, local_thread_id = CREW_THREAD,
                title = "Build iPhone app", provider = "codex", status = "running", status_label = "Working")),
            offlineHosts = if (richetechOffline) setOf("richetech") else emptySet(),
        )
        await { compose.onAllNodes(hasContentDescription("Juniper", substring = true) and avatar).fetchSemanticsNodes().isNotEmpty() }
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        await { exists(CREW_STRIP_BAR) }
        return cores.first { it.saved.id == "lightning" } to cores.firstOrNull { it.saved.id == "richetech" }
    }

    private fun tapCrewStripRow() {
        compose.onNodeWithTag(CREW_STRIP_BAR).performClick()
        await { exists("crew-strip-row-l1") }
        compose.onNodeWithTag("crew-strip-row-l1").performClick()
    }

    private fun focusedCrew(core: FakeCore?) = core!!.events.any { it is EventFocus && it.thread_id == CREW_THREAD }

    @Test fun aCrewChatOnAPairedMachineOpensThereAndBothWaysBackReturnToTheCompanion() {
        val (lightning, richetech) = launchWithCrew(CompanionLinkHost(RICHETECH_RUNTIME, "Richetech"))
        compose.onNodeWithTag(CREW_STRIP_BAR).performClick()
        await { exists("crew-strip-row-l1") }
        // The machine stands where a local row has its workspace.
        compose.onNodeWithTag("crew-strip-row-l1").assert(hasContentDescription("Richetech", substring = true))
        compose.onNode(hasText("Richetech") and hasAnyAncestor(hasTestTag("crew-strip-row-l1")), useUnmergedTree = true).assertExists()
        compose.onNodeWithTag("crew-strip-row-l1").performClick()
        await { hosts.state.value.active == "richetech" && !exists(COMPANION_SCREEN) && focusedCrew(richetech) }
        assertFalse(focusedCrew(lightning))
        compose.onNodeWithText("This chat is no longer on the host.").assertDoesNotExist()
        await { compose.onAllNodesWithText("Richetech", substring = true).fetchSemanticsNodes().isNotEmpty() }

        // "Back to Juniper" returns to Juniper on Lightning, though Richetech doesn't know Juniper.
        await { exists("companion-back-to") }
        compose.onNodeWithTag("companion-back-to").performClick()
        assertFullSizeCompanion("Juniper")
        await { hosts.state.value.active == "lightning" }
        compose.onNodeWithTag("companion-home-host").assertTextEquals("Lightning")

        // And so does system Back.
        await { exists(CREW_STRIP_BAR) }
        tapCrewStripRow()
        await { hosts.state.value.active == "richetech" && !exists(COMPANION_SCREEN) }
        backPress()
        assertFullSizeCompanion("Juniper")
        await { hosts.state.value.active == "lightning" }
        // Nothing stacked: one more Back leaves the companion.
        backPress()
        await { !exists(COMPANION_SCREEN) }
    }

    @Test fun theCrewListUnderMoreOpensTheChatOnItsMachine() {
        val (_, richetech) = launchWithCrew(CompanionLinkHost(RICHETECH_RUNTIME, "Richetech"))
        compose.onNodeWithTag("companion-tab-More").performClick()
        compose.onNodeWithTag("companion-tab-Crew").performClick()
        await { exists("companion-crew") }
        compose.onNode(hasText("Richetech") and hasAnyAncestor(hasTestTag("companion-crew"))).assertExists()
        compose.onNode(hasContentDescription("Build iPhone app", substring = true) and hasAnyAncestor(hasTestTag("companion-crew"))).performClick()
        await { hosts.state.value.active == "richetech" && focusedCrew(richetech) }
    }

    private fun assertStaysWithNotice(message: String) {
        await { exists(LINKED_CHAT_UNAVAILABLE) }
        compose.onNodeWithText(message).assertExists()
        assertEquals("lightning", hosts.state.value.active)
        assertNull(hosts.state.value.pairing)
        assertTrue(cores.none(::focusedCrew))
        compose.onNodeWithText("OK").performClick()
        await { !exists(LINKED_CHAT_UNAVAILABLE) }
        assertFullSizeCompanion("Juniper")
    }

    @Test fun aCrewChatOnAnUnpairedMachineSaysSoAndStaysPut() {
        launchWithCrew(CompanionLinkHost(RICHETECH_RUNTIME, "Richetech"), richetechPaired = false)
        tapCrewStripRow()
        assertStaysWithNotice("It runs on Richetech, which isn't paired with this phone.")
    }

    @Test fun aCrewChatOnAnOfflineMachineSaysSoAndStaysPut() {
        launchWithCrew(CompanionLinkHost(RICHETECH_RUNTIME, "Richetech"), richetechOffline = true)
        tapCrewStripRow()
        assertStaysWithNotice("It runs on Richetech, which is offline right now.")
    }

    @Test fun aLocalCrewChatStillOpensOnTheCompanionsMachine() {
        val (lightning, richetech) = launchWithCrew(null)
        tapCrewStripRow()
        await { !exists(COMPANION_SCREEN) && focusedCrew(lightning) }
        assertEquals("lightning", hosts.state.value.active)
        assertFalse(focusedCrew(richetech))
        backPress()
        assertFullSizeCompanion("Juniper")
    }

    @Test fun aFullMachineStillOffersANewCompanionForAnotherOne() {
        fun entry(id: String, name: String) = CompanionEntry(id, name, thread_id = "th_$id", workspace_id = COMPANIONS_WS)
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("richetech", "Richetech")),
            activeHost = "lightning",
            companionsByHost = mapOf(
                "lightning" to listOf(CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS)) +
                    (2..MAX_COMPANIONS).map { entry("c$it", "Friend $it") },
                "richetech" to emptyList(),
            ),
        )
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithContentDescription("More for Juniper").performClick()
        await { compose.onAllNodes(hasTestTag("companion-menu-new") and isEnabled()).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun activityShowsTwoEventsThatAreAlike() {
        launch(activeCompanionId = JUNIPER)
        val alike = CompanionActivityEvent(ts_ms = NOW - 60_000, kind = "crew_result", summary = "Crew update")
        cores.single().companionActivity = CompanionActivityView(companion_id = JUNIPER, loaded = true, events = listOf(alike, alike))
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithTag("companion-tab-More").performClick()
        compose.onNodeWithTag("companion-tab-Activity").performClick()
        await { compose.onAllNodesWithText("Crew update").fetchSemanticsNodes().size == 2 }
    }

    @Test fun newCompanionHomeMachineSelectsRichetechBindsModelsCreatesAndOpensOnRichetech() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("richetech", "Richetech")),
            activeHost = "lightning",
            companionsByHost = mapOf(
                "lightning" to listOf(CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS)),
                "richetech" to emptyList(),
            ),
            catalogByHost = mapOf(
                "lightning" to Triple("codex", "gpt-5", "GPT-5"),
                "richetech" to Triple("claude", "claude-sonnet-4-5", "Claude Sonnet 4.5"),
            ),
        )
        val lightning = cores.first { it.saved.id == "lightning" }
        val richetech = cores.first { it.saved.id == "richetech" }

        // Open Juniper -> ⋯ -> New companion.
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithContentDescription("More for Juniper").performClick()
        compose.onNodeWithTag("companion-menu-new").performClick()
        await { exists(COMPANION_SETTINGS) && exists("companion-create-home-picker") }

        // Home machine picker shows both Lightning and Richetech near top; select Richetech.
        compose.onNodeWithTag("companion-create-home-lightning").assertExists()
        compose.onNodeWithTag("companion-create-home-richetech").assertExists()
            .performSemanticsAction(SemanticsActions.OnClick) { it() }

        // Brain picker rebinds to Richetech's Claude / Claude Sonnet 4.5 catalog.
        await {
            compose.onAllNodes(hasTestTag("picker:Model") and hasContentDescription("Claude Sonnet 4.5", substring = true))
                .fetchSemanticsNodes().isNotEmpty()
        }

        compose.onNodeWithTag("companion-new-name").performScrollTo().assertIsDisplayed()
            .performSemanticsAction(SemanticsActions.SetText) { it(androidx.compose.ui.text.AnnotatedString("Cedar")) }
        await { compose.onAllNodes(hasTestTag("companion-create") and isEnabled() and hasText("Meet Cedar")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("companion-create").performScrollTo().assertIsDisplayed()
            .performSemanticsAction(SemanticsActions.OnClick) { it() }

        // Create runs strictly on Richetech (never Lightning) and opens Cedar on Richetech with Richetech home label.
        await { richetech.events.any { it is EventCompanionCreate && it.name == "Cedar" && it.provider == "claude" && it.model == "claude-sonnet-4-5" } }
        assertFalse(lightning.events.any { it is EventCompanionCreate })
        await { !exists(COMPANION_SETTINGS) }
        assertFullSizeCompanion("Cedar")
        await { compose.onAllNodes(hasTestTag("companion-home-host") and hasText("Richetech")).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun newCompanionHomeMachineDisconnectPreservesFormAndNeverCreatesElsewhere() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("richetech", "Richetech")),
            activeHost = "lightning",
            companionsByHost = mapOf(
                "lightning" to listOf(CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS)),
                "richetech" to emptyList(),
            ),
            catalogByHost = mapOf(
                "lightning" to Triple("codex", "gpt-5", "GPT-5"),
                "richetech" to Triple("claude", "claude-sonnet-4-5", "Claude Sonnet 4.5"),
            ),
        )
        val lightning = cores.first { it.saved.id == "lightning" }
        val richetech = cores.first { it.saved.id == "richetech" }

        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithContentDescription("More for Juniper").performClick()
        compose.onNodeWithTag("companion-menu-new").performClick()
        await { exists("companion-create-home-richetech") }
        compose.onNodeWithTag("companion-create-home-richetech")
            .performSemanticsAction(SemanticsActions.OnClick) { it() }
        await {
            compose.onAllNodes(hasTestTag("picker:Model") and hasContentDescription("Claude Sonnet 4.5", substring = true))
                .fetchSemanticsNodes().isNotEmpty()
        }

        compose.onNodeWithTag("companion-new-name").performScrollTo().assertIsDisplayed()
            .performSemanticsAction(SemanticsActions.SetText) { it(androidx.compose.ui.text.AnnotatedString("Cedar")) }

        // Drop Richetech offline while Lightning remains online: selected destination stays pinned on Richetech,
        // form text is preserved, unavailability is shown, Create is disabled, and Lightning is never used.
        richetech.offline = true
        signals.network.value = NetworkState(true, "net-richetech-drop")
        await { exists("companion-create-home-unavailable") }
        compose.onNodeWithTag("companion-create-home-richetech").assertIsSelected()
        compose.onNodeWithTag("companion-new-name").performScrollTo().assertTextContains("Cedar")
        compose.onNodeWithTag("companion-create").performScrollTo().assertIsNotEnabled()
        assertFalse(lightning.events.any { it is EventCompanionCreate })
        assertFalse(richetech.events.any { it is EventCompanionCreate })
    }

    @Test fun newCompanionSingleHostShowsHomeByNameWithoutMultiHostPicker() {
        launch(
            savedHosts = listOf(SavedHost("lightning", "Lightning")),
            activeHost = "lightning",
            activeCompanionId = JUNIPER,
        )
        compose.onNode(avatar).performClick()
        assertFullSizeCompanion("Juniper")
        compose.onNodeWithContentDescription("More for Juniper").performClick()
        compose.onNodeWithTag("companion-menu-new").performClick()
        await { exists("companion-create-home-single") }
        compose.onNodeWithTag("companion-create-home-single").assertTextContains("Lightning")
        assertFalse(exists("companion-create-home-picker"))
    }

    /** A paired host that syncs through a timer and serves its configured companions. */
    private class FakeCore(
        val saved: SavedHost,
        activeCompanionId: String = ASTRA,
        private val requireFocusBeforeThread: Boolean = false,
        initialCompanions: List<CompanionEntry> = listOf(
            CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS),
            CompanionEntry(ASTRA, "Astra", thread_id = ASTRA_THREAD, workspace_id = COMPANIONS_WS),
        ),
        @Volatile var question: ChatQuestionCard? = null,
        private val history: List<ChatQuestionCard> = emptyList(),
        toolRows: List<ChatRow> = emptyList(),
        private val defaultProvider: String = "codex",
        private val defaultModel: String = "gpt-5",
        private val defaultModelLabel: String = "GPT-5",
        private val crewLink: CompanionLink? = null,
        runtimeId: String? = null,
        @Volatile var offline: Boolean = false,
    ) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        @Volatile var freed = false
        @Volatile var voiceSupported = true
        @Volatile private var activeId = activeCompanionId
        @Volatile private var lastCreated: CompanionCreated? = null
        private val companions = CopyOnWriteArrayList(initialCompanions)
        @Volatile private var focusedThread: String? = null
        private val extraRows = CopyOnWriteArrayList(toolRows)
        /** Leaves `skill_open` pending until [answerSkill]. */
        @Volatile var holdSkill = false
        @Volatile private var openedSkill: OpenedSkill? = null
        @Volatile private var skillIntent: String? = null
        @Volatile private var companionSkills = CompanionSkillsView()
        @Volatile var companionActivity = CompanionActivityView()
        fun answerSkill() {
            openedSkill = openedSkill?.copy(status = "ready", content = SKILL_TEXT)
            skillIntent?.let { operations[it] = Operation(it, "succeeded", null) }
        }
        @Volatile private var row = HostView(saved.id, saved.label, null, runtimeId, null, "idle", Lifecycle.background, "paired", "empty",
            if (question != null || history.isNotEmpty()) listOf("chat.questions.v1") else emptyList(),
            if (question != null || history.isNotEmpty()) listOf("chat:read", "chat:write") else emptyList(), null, null, false, null)
        private val replies = mutableMapOf<String, String>()
        @Volatile private var synced = false
        private val drafts = ConcurrentHashMap<String, String>()
        private val threadSelectors = ConcurrentHashMap<String, Pair<String, String>>()
        private val extraSelectors = CopyOnWriteArrayList<String>()
        private val operations = ConcurrentHashMap<String, Operation>()
        private var sequence = 0
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            val effects = mutableListOf<Effect>()
            when (decoded) {
                is EventQuestionList -> {
                    val items = listOfNotNull(question?.takeIf { it.status == "open" || decoded.thread_id == it.thread_id }) +
                        history.filter { decoded.thread_id == it.thread_id }
                    replies[decoded.intent_id] = CoreJson.encodeToString(mapOf("items" to items))
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventQuestionAnswer -> {
                    val card = checkNotNull(question)
                    check(decoded.id == card.id && card.status == "open")
                    question = card.copy(status = "resolved", answers = decoded.answers)
                    replies[decoded.intent_id] = CoreJson.encodeToString(question)
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventForeground -> {
                    row = row.copy(lifecycle = Lifecycle.foreground)
                    if (row.phase != "ready") { row = row.copy(phase = "connecting", sync_state = "loading"); effects.add(EffectSetTimer("t${sequence++}", "1", "sync", 10, "test")) }
                }
                is EventNetworkChanged -> {
                    if (offline) row = row.copy(phase = "failed", connection = "reconnecting", connection_notice = true)
                    else if (synced) row = row.copy(phase = "ready", connection = "ready", connection_notice = false)
                }
                is EventRetryConnection -> {
                    if (!offline) { synced = true; row = row.copy(phase = "ready", sync_state = "ready", connection = "ready", connection_notice = false) }
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventTimerFired -> if (offline) row = row.copy(phase = "failed", connection = "reconnecting", connection_notice = true)
                    else if (decoded.timer_id == "sync") { synced = true; row = row.copy(phase = "ready", sync_state = "ready", connection = "ready", connection_notice = false) }
                is EventFocus -> {
                    if (decoded.thread_id != null) {
                        focusedThread = decoded.thread_id
                        val ws = decoded.workspace_id ?: COMPANIONS_WS
                        val threadSel = chatSelector("thread", ws, decoded.thread_id)
                        threadSelectors[threadSel] = ws to decoded.thread_id
                        extraSelectors.addIfAbsent(threadSel)
                        extraSelectors.addIfAbsent(chatSelector("composer", ws, decoded.thread_id))
                    }
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventSkillOpen -> {
                    openedSkill = OpenedSkill(decoded.workspace_id, decoded.thread_id, decoded.tool_call_id, decoded.name)
                    skillIntent = decoded.intent_id
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "pending", null)
                    if (!holdSkill) answerSkill()
                }
                is EventSkillClose -> { openedSkill = null; skillIntent = null }
                is EventCompanionSkillsRefresh -> companionSkills = companionSkills.copy(companion_id = decoded.id, loaded = true, supported = true, total = 2,
                    skills = listOf(CompanionSkill(name = "deploy", fingerprint = "1"), CompanionSkill(name = "triage", fingerprint = "2")))
                is EventCompanionSkillOpen -> companionSkills = companionSkills.copy(companion_id = decoded.id,
                    opened = CompanionOpenedSkill(name = decoded.name, content = "Own ${decoded.name} text", fingerprint = "1"))
                is EventCompanionCreate -> {
                    val newId = "cmp_${decoded.name.lowercase()}_${sequence++}"
                    val newThread = "th_$newId"
                    companions.add(CompanionEntry(newId, decoded.name, thread_id = newThread, workspace_id = COMPANIONS_WS))
                    lastCreated = CompanionCreated(decoded.intent_id, newId)
                    activeId = newId
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventCompanionSetActive -> {
                    activeId = decoded.id
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventCompanionUpdate -> {
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventDraftSet -> {
                    val compSel = chatSelector("composer", decoded.workspace_id, decoded.thread_id)
                    drafts[compSel] = decoded.text
                    extraSelectors.addIfAbsent(compSel)
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventSend -> {
                    val compSel = chatSelector("composer", decoded.workspace_id, decoded.thread_id)
                    val sentText = drafts[compSel].orEmpty()
                    drafts[compSel] = ""
                    extraRows.add(ChatRow(id = "user-${sequence++}", kind = "message", role = "user", author = "You", body = sentText, delivery = "sent", message_id = "m-user-$sequence"))
                    extraRows.add(ChatRow(id = "asst-${sequence++}", kind = "message", role = "assistant", author = "Juniper", body = "Reply from Juniper on ${saved.label}", delivery = "sent", message_id = "m-asst-$sequence"))
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                else -> Unit
            }
            val threadIds = companions.map { it.thread_id }.filter { it.isNotEmpty() }
            effects.add(EffectStateChanged("s${sequence++}", "1", "1", listOf("hosts", "home", "workspaces", "manage", "voice", COMPANION_SELECTOR, "operations", "companion_skills", "companion_activity") +
                threadIds.flatMap { listOf(chatSelector("thread", COMPANIONS_WS, it), chatSelector("composer", COMPANIONS_WS, it)) } + extraSelectors))
            return CoreJson.encodeToString(EffectBatch(1, "1", effects)).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when {
            selector.startsWith("questions:") -> """{"data":${replies.getValue(selector.removePrefix("questions:"))}}"""
            selector.startsWith("thread:") -> companionThread(selector)
            selector.startsWith("composer:") -> composer(selector)
            selector == "opened_skill" -> CoreJson.encodeToString(OpenedSkillQuery(1, "1", OpenedSkillView(openedSkill), null))
            selector == "companion_activity" -> CoreJson.encodeToString(CompanionActivityQuery(1, "1", companionActivity, null))
            selector == "companion_skills" -> CoreJson.encodeToString(CompanionSkillsQuery(1, "1", companionSkills, null))
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            else -> query(selector)
        }.encodeToByteArray()

        private fun query(selector: String): String = when (selector) {
            "home" -> CoreJson.encodeToString(if (synced) HOME
                else HomeQuery(1, "1", HomeView(emptyList(), row.sync_state == "loading", false, emptyList(), null), null))
            "workspaces" -> CoreJson.encodeToString(if (synced) WORKSPACES
                else WorkspacesQuery(1, "1", WorkspacesView(emptyList(), row.sync_state == "loading", false, null, HistoryView("", emptyList(), null, false, null)), null))
            "manage" -> CoreJson.encodeToString(ManageQuery(1, "1", ManageView(
                operations = emptyList(),
                directory = ManageDirectory(),
                new_chat = ManageNewChat(
                    workspace_id = WORKSPACES.data?.items?.firstOrNull()?.workspace_id,
                    selection = ChatSelection(provider = defaultProvider, model = defaultModel),
                    providers = listOf(ChatChoice(defaultProvider, defaultProvider.replaceFirstChar { it.uppercase() }, enabled = true)),
                    catalogs = ChatCatalogs(models = listOf(ChatChoice(defaultModel, defaultModelLabel, enabled = true))),
                    loading = false,
                    can_create = true,
                ),
                can_manage_workspaces = true,
                can_create_threads = true,
            ), null))
            "voice" -> CoreJson.encodeToString(VoiceQuery(1, "1", VoiceView(loaded = synced, supported = voiceSupported), null))
            COMPANION_SELECTOR -> CoreJson.encodeToString(CompanionQuery(1, "1", CompanionView(loaded = synced, active_id = activeId,
                can_edit = !offline,
                last_created = lastCreated,
                companions = if (synced) companions.toList() else emptyList(),
                crew = crewLink?.takeIf { synced }?.let { CompanionCrew(workspace_id = COMPANIONS_WS, thread_id = JUNIPER_THREAD, links = listOf(it),
                    summary = CompanionCrewSummary(working_count = 1, active_count = 1, label = "1 crew working"), loaded = true) } ?: CompanionCrew()), null))
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }

        /** Serves the d06 rich thread under the requested workspace/thread ids. */
        private fun companionThread(selector: String): String {
            val (ws, id) = threadSelectors[selector]
                ?: companions.firstOrNull { it.thread_id.isNotEmpty() && selector == chatSelector("thread", it.workspace_id, it.thread_id) }
                    ?.let { it.workspace_id to it.thread_id }
                ?: (COMPANIONS_WS to JUNIPER_THREAD)
            if (requireFocusBeforeThread && focusedThread != id) {
                return CoreJson.encodeToString(ThreadQuery(1, "1", null, null))
            }
            val query = CoreJson.decodeFromString<ThreadQuery>(fixture("thread-rich"))
            val data = query.data!!
            return CoreJson.encodeToString(query.copy(data = data.copy(
                thread = data.thread.copy(workspace_id = ws, thread_id = id),
                rows = data.rows + extraRows,
            )))
        }

        private fun composer(selector: String): String {
            val base = CoreJson.parseToJsonElement(fixture("composer-idle")).jsonObject
            val data = base["data"]!!.jsonObject.let { d ->
                val text = drafts[selector] ?: return@let d
                JsonObject(d + ("draft" to JsonObject(d["draft"]!!.jsonObject + ("text" to JsonPrimitive(text)))))
            }
            return JsonObject(base + ("data" to data)).toString()
        }

        private fun fixture(name: String) = CompanionDockNavigationTest::class.java.getResource("/fixtures/d06/$name.json")!!.readText()
        override fun free(host: Long) { freed = true }
    }

    private companion object {
        const val NOW = 1_700_000_100_000L
        const val SKILL_TEXT = "Council instructions"
        const val HOST = "h"
        const val JUNIPER = "cmp_juniper"
        const val ASTRA = "cmp_astra"
        const val COMPANIONS_WS = "verde-companions"
        const val JUNIPER_THREAD = "th_juniper"
        const val ASTRA_THREAD = "th_astra"
        const val CREW_WS = "ws-remote"
        const val CREW_THREAD = "th_crew"
        const val RICHETECH_RUNTIME = "9f8e7d6c5b4a39281706f5e4d3c2b1a0"
        /** A bottom-visible message of the companion's conversation (from d06 thread-rich). */
        const val TRANSCRIPT_TEXT = "Provider restarted after an update."
        private fun read(name: String) = CompanionDockNavigationTest::class.java.getResource("/fixtures/k09/$name")!!.readText()
        val HOME: HomeQuery = CoreJson.decodeFromString(read("home-live.json"))
        val WORKSPACES: WorkspacesQuery = CoreJson.decodeFromString(read("workspaces-live.json"))
    }
}
