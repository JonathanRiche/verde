package dev.verdeai.app

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.width
import dev.verdeai.core.ChatCatalogs
import dev.verdeai.core.ChatChoice
import dev.verdeai.core.ChatRow
import dev.verdeai.core.ChatSelection
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w1400dp-h900dp")
// Real text measurement: the default mode's fake metrics can't tell whether a label fits.
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class AdaptiveLayoutTest {
    @get:Rule val compose = createComposeRule()

    private val everyTier = WindowTier.entries

    @Test fun widthThresholdsPickTheTier() {
        // 320dp is a cover screen; ~750dp the Fold's inner screen, under Material's 840dp "expanded".
        mapOf(320f to WindowTier.Compact, 599.9f to WindowTier.Compact,
            600f to WindowTier.Medium, 699.9f to WindowTier.Medium,
            700f to WindowTier.TwoPane, 750f to WindowTier.TwoPane, 999.9f to WindowTier.TwoPane,
            1000f to WindowTier.ThreePane, 1400f to WindowTier.ThreePane)
            .forEach { (width, tier) -> assertEquals("$width dp", tier, windowTier(width)) }
    }

    @Test fun mossNeverPlacesItselfUnlessOpened() {
        for (tier in everyTier) for (collapsed in listOf(false, true)) for (pairing in listOf(false, true)) {
            assertEquals(MossPlacement.None, shellPanes(tier, collapsed, mossOpen = false, pairing).moss)
        }
    }

    @Test fun anOpenMossGoesWhereTheWindowHasRoom() {
        fun moss(tier: WindowTier) = shellPanes(tier, collapsed = false, mossOpen = true, pairing = false)
        assertEquals(ShellPanes(SidebarMode.Hidden, MossPlacement.Sheet), moss(WindowTier.Compact))
        assertEquals(ShellPanes(SidebarMode.Hidden, MossPlacement.Sheet), moss(WindowTier.Medium))
        // Below 1000dp the companion is a sheet over list + chat; it never takes the list's place.
        assertEquals(ShellPanes(SidebarMode.Full, MossPlacement.Sheet), moss(WindowTier.TwoPane))
        assertEquals(ShellPanes(SidebarMode.Full, MossPlacement.ThirdPane), moss(WindowTier.ThreePane))
    }

    @Test fun sidebarIsPermanentOnlyFromTwoPanes() {
        fun sidebar(tier: WindowTier, collapsed: Boolean = false, pairing: Boolean = false) = shellPanes(tier, collapsed, false, pairing).sidebar
        assertEquals(SidebarMode.Hidden, sidebar(WindowTier.Compact))
        assertEquals(SidebarMode.Hidden, sidebar(WindowTier.Medium))
        assertEquals(SidebarMode.Full, sidebar(WindowTier.TwoPane))
        assertEquals(SidebarMode.Full, sidebar(WindowTier.ThreePane))
        // Collapsing reclaims the sidebar's entire width (no residual rail).
        assertEquals(SidebarMode.Hidden, sidebar(WindowTier.TwoPane, collapsed = true))
        assertEquals(SidebarMode.Hidden, sidebar(WindowTier.ThreePane, collapsed = true))
        assertEquals(foldWidth, contentWidthDp(shellPanes(WindowTier.TwoPane, collapsed = true, mossOpen = false, pairing = false, widthDp = foldWidth), foldWidth))
        assertEquals(SidebarMode.Hidden, sidebar(WindowTier.Compact, collapsed = true))
        assertEquals(SidebarMode.Hidden, sidebar(WindowTier.TwoPane, pairing = true))
    }

    @Test fun hingeClearanceKeepsBothPanesAwayFromTabletopCrease() {
        val parts = hingeSegments(50f, 900f, 450f, 450f, 8f)!!
        assertEquals(392f, parts.before)
        assertEquals(16f, parts.gap)
        assertEquals(442f, parts.after)
        assertEquals(null, hingeSegments(500f, 900f, 450f, 450f, 8f))
    }

    @Test
    @Config(sdk = [35], qualifiers = "w750dp-h900dp")
    fun bookPostureSeparatesPanesAndKeepsContentState() {
        var folded by mutableStateOf(false)
        compose.setContent {
            val density = androidx.compose.ui.platform.LocalDensity.current.density
            val hinge = HalfOpenHinge(androidx.compose.ui.geometry.Rect(373f * density, 0f, 377f * density, 900f * density), false)
            CompositionLocalProvider(LocalWindowTier provides WindowTier.TwoPane, LocalHalfOpenHinge provides if (folded) hinge else null) {
                AdaptiveShellFrame(shellPanes(WindowTier.TwoPane, false, false, false),
                    sidebar = { Text("Chats") }, rail = {}, moss = {}) {
                    var count by rememberSaveable { mutableIntStateOf(0) }
                    Column {
                        Text("tier ${LocalWindowTier.current}")
                        TextButton({ count++ }) { Text("count $count") }
                    }
                }
            }
        }
        compose.onNodeWithText("count 0").performClick()
        folded = true
        compose.waitForIdle()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertWidthIsEqualTo(365.dp)
        val content = compose.onNodeWithTag(SHELL_CONTENT).getUnclippedBoundsInRoot()
        assertEquals(385.dp, content.left)
        compose.onNodeWithText("tier Compact").assertExists()
        compose.onNodeWithText("count 1").assertExists()
        folded = false
        compose.waitForIdle()
        compose.onNodeWithTag(SHELL_SIDEBAR).assertWidthIsEqualTo(SIDEBAR_WIDTH)
        compose.onNodeWithText("count 1").assertExists()
    }

    @Test fun chatTitleSharesOneBarAndOnlyAddsSubtitleWhenOneDefaultSizeLineFits() {
        var width by mutableIntStateOf(360)
        var scale by mutableStateOf(1f)
        var title by mutableStateOf("Chat")
        compose.setContent {
            VerdeTheme {
                val density = LocalDensity.current
                CompositionLocalProvider(LocalDensity provides Density(density.density, scale)) {
                    Box(Modifier.requiredWidth(width.dp)) {
                        VerdeTopBar(showWorkspaceMenu = false, companion = false,
                            title = { TranscriptTitle(title, "codex") },
                            navigationIcon = { Box(Modifier.size(96.dp, 48.dp).testTag("navigation")) },
                            actions = { Row { Box(Modifier.size(48.dp).testTag("companion")); Box(Modifier.size(48.dp).testTag("actions")) } })
                    }
                }
            }
        }
        for (w in listOf(360, 411)) for (s in listOf(1f, 1.3f, 2f)) for (t in listOf("Chat", "Investigate transcript memory growth")) {
            compose.runOnIdle { width = w; scale = s; title = t }
            val layouts = mutableListOf<TextLayoutResult>()
            compose.onNodeWithText(t).performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
            assertTrue("$w dp/$s: at most two title lines", layouts.single().lineCount <= 2)
            if (t != "Chat") assertEquals("wrap before truncating", 2, layouts.single().lineCount)
            val bounds = compose.onNodeWithText(t).getUnclippedBoundsInRoot()
            val nav = compose.onNodeWithTag("navigation").getUnclippedBoundsInRoot()
            val actions = compose.onNodeWithTag("actions").getUnclippedBoundsInRoot()
            val companion = compose.onNodeWithTag("companion").getUnclippedBoundsInRoot()
            assertTrue("title uses flexible middle", bounds.left >= nav.right && bounds.right <= companion.left)
            val middle = (bounds.top + bounds.bottom) / 2
            assertTrue("title stays in the controls' bar", middle >= actions.top && middle <= actions.bottom)
            assertEquals(nav.top, actions.top)
            assertEquals(companion.top, actions.top)
            if (s == 1f && t == "Chat") compose.onNodeWithText("Codex").assertExists()
            else compose.onNodeWithText("Codex").assertDoesNotExist()
        }
    }

    /** The frame at a real measured width, with a Moss flag the test controls. */
    private fun frame(width: Int, mossOpen: () -> Boolean, collapsed: () -> Boolean = { false }) {
        compose.setContent {
            Box(Modifier.requiredWidth(width.dp)) {
                AdaptiveWindow {
                    val tier = LocalWindowTier.current
                    val panes = shellPanes(tier, collapsed(), mossOpen(), pairing = false)
                    AdaptiveShellFrame(panes, sidebar = { Text("Chats") }, rail = { Text("Rail") },
                        moss = { Text("Moss") }, content = { Text("Content") })
                }
            }
        }
    }

    private fun contentWidth() = compose.onNodeWithTag(SHELL_CONTENT).getUnclippedBoundsInRoot().width

    @Test fun closedMossReservesNoSpaceAtTwoPanes() {
        frame(750, { false })
        compose.onNodeWithTag(SHELL_SIDEBAR).assertWidthIsEqualTo(SIDEBAR_WIDTH)
        compose.onNodeWithTag(SHELL_MOSS).assertDoesNotExist()
        contentWidth().let { assertTrue("$it", it >= (750 - 300 - 2).dp) }
    }

    @Test fun closedMossReservesNoSpaceAtThreePanes() {
        frame(1200, { false })
        compose.onNodeWithTag(SHELL_MOSS).assertDoesNotExist()
        contentWidth().let { assertTrue("$it", it >= (1200 - 300 - 2).dp) }
    }

    /** Below 1000dp the companion is a sheet: the list keeps its place and no pane is carved out for it. */
    @Test fun aTwoPaneCompanionKeepsTheListAndTakesNoPane() {
        var open by mutableStateOf(false)
        frame(750, { open })
        compose.onNodeWithText("Chats").assertExists()
        open = true
        compose.waitForIdle()
        compose.onNodeWithText("Chats").assertExists()
        compose.onNodeWithTag(SHELL_MOSS).assertDoesNotExist()
        contentWidth().let { assertTrue("$it", it >= (750 - 300 - 2).dp) }
    }

    @Test fun mossGetsItsOwnPaneOnAWideWindow() {
        frame(1200, { true })
        compose.onNodeWithText("Chats").assertExists()
        compose.onNodeWithText("Moss").assertExists()
        compose.onNodeWithTag(SHELL_MOSS).assertWidthIsEqualTo(MOSS_PANE_WIDTH)
    }

    @Test fun nothingBesideTheContentBelowTwoPanes() {
        frame(650, { false })
        compose.onNodeWithTag(SHELL_SIDEBAR).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_RAIL).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_CONTENT).assertWidthIsEqualTo(650.dp)
    }

    @Test fun collapsedSidebarReclaimsFullWidthWithNoRail() {
        frame(750, { false }, collapsed = { true })
        compose.onNodeWithTag(SHELL_SIDEBAR).assertDoesNotExist()
        compose.onNodeWithTag(SHELL_RAIL).assertDoesNotExist()
        compose.onNodeWithText("Rail").assertDoesNotExist()
        compose.onNodeWithTag(SHELL_CONTENT).assertWidthIsEqualTo(750.dp)
    }

    /**
     * A fold recreates the activity at another width. `rememberSaveable` keys on the call path, so
     * the content (the NavHost, the transcript's scroll) must keep its path between layouts.
     */
    @Test fun contentStateSurvivesRecreationAtAnotherWidth() {
        var width by mutableIntStateOf(400)
        var moss by mutableStateOf(false)
        val tester = StateRestorationTester(compose)
        tester.setContent {
            Box(Modifier.requiredWidth(width.dp)) {
                AdaptiveWindow {
                    val panes = shellPanes(LocalWindowTier.current, collapsed = false, mossOpen = moss, pairing = false)
                    AdaptiveShellFrame(panes, sidebar = { Text("Chats") }, rail = {}, moss = { Text("Moss") }) {
                        var count by rememberSaveable { mutableIntStateOf(0) }
                        TextButton(onClick = { count++ }, Modifier.testTag("counter")) { Text("count $count") }
                    }
                }
            }
        }
        compose.onNodeWithTag("counter").performClick()
        compose.onNodeWithText("count 1").assertExists()

        // Unfold, fold, and unfold with Moss open at each pane count.
        for ((w, m) in listOf(750 to false, 400 to false, 750 to true, 1200 to true, 650 to false)) {
            width = w
            moss = m
            tester.emulateSavedInstanceStateRestore()
            compose.onNodeWithText("count 1").assertExists()
        }
    }

    @Test fun transcriptTextAndToolsAreCappedButDiffsGoWide() {
        val message = TranscriptItem.Message(ChatRow("m", "assistant", body = "hello"))
        val diff = TranscriptItem.Diff(ChatRow("d", "tool", kind = "diff", body = "@@"))
        val tool = TranscriptItem.Tool(ChatRow("t", "tool", kind = "tool", body = "ls"))
        assertFalse(transcriptItemGoesWide(message))
        assertTrue(transcriptItemGoesWide(diff))
        assertFalse(transcriptItemGoesWide(tool))
        compose.setContent {
            CompositionLocalProvider(LocalWindowTier provides WindowTier.ThreePane) {
                Box(Modifier.requiredWidth(1200.dp)) {
                    androidx.compose.foundation.layout.Column(Modifier.fillMaxWidth()) {
                        TranscriptItemFrame(message) { Box(Modifier.fillMaxWidth().testTag("message")) }
                        TranscriptItemFrame(diff) { Box(Modifier.fillMaxWidth().testTag("diff")) }
                    }
                }
            }
        }
        compose.onNodeWithTag("message").assertWidthIsEqualTo(TRANSCRIPT_TEXT_MAX_WIDTH)
        compose.onNodeWithTag("diff").assertWidthIsEqualTo(1200.dp)
    }

    @Test fun phoneTranscriptIsNotCapped() {
        val message = TranscriptItem.Message(ChatRow("m", "assistant", body = "hello"))
        compose.setContent {
            Box(Modifier.requiredWidth(900.dp)) {
                TranscriptItemFrame(message) { Box(Modifier.fillMaxWidth().testTag("message")) }
            }
        }
        compose.onNodeWithTag("message").assertWidthIsEqualTo(900.dp)
    }

    /** Laid out on one line, not ellipsized, and within its measured box. */
    private fun overflows(text: String): Boolean {
        val results = mutableListOf<TextLayoutResult>()
        compose.onNode(hasText(text), useUnmergedTree = true).fetchSemanticsNode().config[SemanticsActions.GetTextLayoutResult].action?.invoke(results)
        val layout = results.single()
        return layout.lineCount != 1 || layout.isLineEllipsized(0) || layout.getLineRight(0) > layout.size.width + 1f
    }

    @Test fun sidebarTabsDoNotTruncate() {
        compose.setContent {
            VerdeTheme {
                Box(Modifier.requiredWidth(SIDEBAR_WIDTH)) {
                    WorkspaceDrawer(BrowseState(), Routes.HOME, visible = true, onClose = {}, onTab = {}, onThread = { _, _ -> },
                        onHistory = {}, scope = null, onScope = {}, onNewChat = {}, persistent = true)
                }
            }
        }
        listOf("Home", "Workspaces", "Hosts").forEach { assertFalse(it, overflows(it)) }
        compose.onNodeWithContentDescription("Collapse sidebar").assertExists()
        compose.onNodeWithContentDescription("Close workspace drawer").assertDoesNotExist()
    }

    private val longModel = "A rather long model display name"

    private fun composerRow(width: Int) {
        val catalogs = ChatCatalogs(models = listOf(ChatChoice("m", longModel)),
            efforts = listOf(ChatChoice("low", "Low"), ChatChoice("high", "High")),
            access = listOf(ChatChoice("ask", "Ask first")))
        compose.setContent {
            VerdeTheme {
                Box(Modifier.requiredWidth(width.dp)) {
                    WideComposerRow(catalogs, ChatSelection(provider = "claude", model = "m", effort = "high", access = "ask"), "claude",
                        fresh = false, onPicker = {}, attach = { Text("Attach") }, actions = { Text("Send") })
                }
            }
        }
    }

    @Test fun wideComposerKeepsEveryControlOnOneRow() {
        composerRow(700)
        val top = { label: String -> compose.onNode(hasText(label), useUnmergedTree = true).getUnclippedBoundsInRoot().let { (it.top + it.bottom) / 2 } }
        val center = top(longModel)
        listOf("Attach", "High", "Ask first", "Send").forEach { label ->
            assertTrue("$label centered with the model", (top(label) - center).value.let { kotlin.math.abs(it) < 2f })
        }
    }

    @Test fun modelChipNeitherTruncatesWithRoomNorStretches() {
        composerRow(700)
        assertFalse(overflows(longModel))
        val text = compose.onNode(hasText(longModel), useUnmergedTree = true).getUnclippedBoundsInRoot()
        val send = compose.onNodeWithText("Send").getUnclippedBoundsInRoot()
        val access = compose.onNode(hasText("Ask first"), useUnmergedTree = true).getUnclippedBoundsInRoot()
        // Unused room stays after the chips, before send, rather than inside the model chip.
        assertTrue("room was left for send", send.left - access.right > 40.dp)
        assertTrue("label starts the chip", text.left < access.left)
    }

    @Test fun narrowChatKeepsTheRowOnScreen() {
        composerRow(380)
        val send = compose.onNodeWithText("Send").getUnclippedBoundsInRoot()
        assertTrue("send is inside the row: ${send.right}", send.right <= 380.dp)
        compose.onNodeWithContentDescription("Access: Ask first. Change").assertExists()
    }

    private fun dockState(opened: Boolean = false, talk: BubbleTalk? = null, live: BubbleLive? = null, onToggle: () -> Unit = {}) =
        CompanionDockState("Moss", AvatarSpec("moss"), CompanionState.Idle, 2, false, BubbleChip("Moss: replied") {}, talk, live, opened, onToggle)

    @Test fun dockKeepsTheBubblesAffordances() {
        val taps = mutableListOf<String>()
        val talk = BubbleTalk(TalkState.Idle, 0f, false, null, start = { taps += "talk"; true }, move = {}, release = {}, cancel = {},
            stopSpeaking = { taps += "quiet" }, clearError = {})
        val live = BubbleLive(false, { 0f }) { taps += "live" }
        compose.setContent { VerdeTheme { CompanionDock(dockState(talk = talk, live = live, onToggle = { taps += "open" })) } }
        compose.onNodeWithText("Moss: replied").assertExists()
        compose.onNodeWithContentDescription("Moss, 2 things need you").assertHasClickAction().performClick()
        compose.onNodeWithContentDescription("Talk to Moss").performClick()
        compose.onNodeWithContentDescription("Start live voice").performClick()
        assertEquals(listOf("quiet", "open", "talk", "live"), taps)
    }

    @Test fun dockTalkTapsToSendAndCanCancel() {
        val taps = mutableListOf<String>()
        val talk = BubbleTalk(TalkState.Listening("hi", false), 0f, false, null, start = { true }, move = {},
            release = { taps += "send" }, cancel = { taps += "cancel" }, stopSpeaking = {}, clearError = {})
        compose.setContent { VerdeTheme { CompanionDock(dockState(talk = talk)) } }
        compose.onNodeWithContentDescription("Stop and send").performClick()
        compose.onNodeWithContentDescription("Cancel recording").performClick()
        assertEquals(listOf("send", "cancel"), taps)
    }

    @Test fun sidePanesInheritTheThemeTextColor() {
        var sidebar: androidx.compose.ui.graphics.Color? = null
        var moss: androidx.compose.ui.graphics.Color? = null
        var text: androidx.compose.ui.graphics.Color? = null
        compose.setContent {
            VerdeTheme {
                text = VerdeColors.Text
                AdaptiveShellFrame(ShellPanes(SidebarMode.Full, MossPlacement.ThirdPane),
                    sidebar = { sidebar = androidx.compose.material3.LocalContentColor.current },
                    moss = { moss = androidx.compose.material3.LocalContentColor.current }, content = {})
            }
        }
        compose.waitForIdle()
        assertEquals(text, sidebar)
        assertEquals(text, moss)
    }

    @Test fun sidebarToggleUsesDistinctShowAndHideLabelsAndMinTouchTarget() {
        var visible by mutableStateOf(true)
        compose.setContent {
            VerdeTheme {
                SidebarToggleButton(SidebarToggleState(visible = visible, onToggle = { visible = !visible }))
            }
        }
        val toggle = compose.onNodeWithTag(SIDEBAR_TOGGLE)
        toggle.assertContentDescriptionEquals("Hide sidebar")
            .assertTouchWidthIsEqualTo(48.dp)
            .assertTouchHeightIsEqualTo(48.dp)
            .performClick()
        toggle.assertContentDescriptionEquals("Show sidebar")
            .assertTouchWidthIsEqualTo(48.dp)
            .assertTouchHeightIsEqualTo(48.dp)
            .performClick()
        toggle.assertContentDescriptionEquals("Hide sidebar")
    }

    // ---- Three-pane overflow (companion + chat + agents on a foldable) ----

    /** Galaxy Fold, unfolded: about 882dp wide, the two-pane tier. */
    private val foldWidth = 882f

    @Test fun foldWithTheCompanionOpenKeepsTheChatAtItsMinimumAndDropsTheAgentsPanel() {
        val tier = windowTier(foldWidth)
        assertEquals(WindowTier.TwoPane, tier)
        // The chat with its Agents panel and no companion: the sidebar collapses to the rail and both fit.
        val before = shellPanes(tier, collapsed = true, mossOpen = false, pairing = false, widthDp = foldWidth)
        assertTrue(agentsPanelFits(contentWidthDp(before, foldWidth)))
        // The companion opens as a sheet below 1000dp: the chat and its Agents panel keep their room.
        val open = shellPanes(tier, collapsed = true, mossOpen = true, pairing = false, widthDp = foldWidth)
        assertEquals(MossPlacement.Sheet, open.moss)
        val chat = contentWidthDp(open, foldWidth)
        assertTrue(chat >= CHAT_MIN_WIDTH_DP)
        assertTrue(agentsPanelFits(chat))
    }

    @Test fun aCompanionThatWouldSqueezeTheChatBecomesASheet() {
        // A third pane needs sidebar + companion + 360dp of chat; otherwise the companion is the sheet.
        assertEquals(MossPlacement.ThirdPane, shellPanes(WindowTier.ThreePane, false, true, false, widthDp = 1000f).moss)
        assertEquals(MossPlacement.Sheet, shellPanes(WindowTier.ThreePane, false, true, false, widthDp = 900f).moss)
        assertEquals(MossPlacement.Sheet, shellPanes(WindowTier.TwoPane, false, true, false, widthDp = 650f).moss)
        // Closed stays closed at any width.
        assertEquals(MossPlacement.None, shellPanes(WindowTier.ThreePane, false, false, false, widthDp = 500f).moss)
    }

    @Test fun bookPostureLeavesNoRoomForTheAgentsSidePanel() {
        // Half-open in book posture: the content pane is the half after the hinge.
        val segments = hingeSegments(0f, foldWidth, foldWidth / 2 - 4f, foldWidth / 2 + 4f, 8f)!!
        assertTrue(segments.after >= CHAT_MIN_WIDTH_DP)
        assertFalse(agentsPanelFits(segments.after))
    }

    @Test fun theChatNeverGoesBelowItsMinimumWidthOnAnyDockedWindow() {
        var w = TWO_PANE_WINDOW_DP
        while (w <= 1800f) {
            val tier = windowTier(w)
            for (collapsed in listOf(false, true)) for (moss in listOf(false, true)) {
                val panes = shellPanes(tier, collapsed, moss, pairing = false, widthDp = w)
                assertTrue("w=$w collapsed=$collapsed moss=$moss $panes", contentWidthDp(panes, w) >= CHAT_MIN_WIDTH_DP)
            }
            w += 10f
        }
    }

    @Test fun narrowAgentsBarStaysOnSingleLines() {
        compose.setContent {
            VerdeTheme {
                Box(Modifier.requiredWidth(160.dp)) {
                    AgentsWaitingBar(dev.verdeai.core.ChatOrchestration(waiting_count = 1, working_count = 1, title = "Waiting on 1 agent",
                        summary = "1 working")) {}
                }
            }
        }
        val results = mutableListOf<TextLayoutResult>()
        compose.onNodeWithTag(AGENTS_BAR_TITLE, useUnmergedTree = true).fetchSemanticsNode()
            .config[SemanticsActions.GetTextLayoutResult].action?.invoke(results)
        assertEquals(1, results.single().lineCount)
        compose.onNodeWithTag(AGENTS_BAR_ACTION).assertHasClickAction().assertWidthIsEqualTo(48.dp)
    }
}
