package dev.verdeai.app

import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.ui.unit.dp
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.assertContentDescriptionEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** S1: content screens carry the companion in their top app bar. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class CompanionHeaderTest {
    @get:Rule val compose = createComposeRule()

    private fun state(count: Int, running: Boolean = false, failed: Int = 0, onToggle: () -> Unit) = CompanionDockState("Sprout", AvatarSpec("sprout"), CompanionState.Idle, count,
        running = running, chip = BubbleChip(null) {}, talk = null, live = null, opened = false, onToggle = onToggle, failed = failed)

    @Test fun topBarShowsTheCompanionWithItsBadgeAndOpensIt() {
        var opened = 0
        var header by mutableStateOf<CompanionDockState?>(state(1) { opened++ })
        compose.setContent {
            VerdeTheme {
                CompositionLocalProvider(LocalCompanionHeader provides header) {
                    VerdeTopBar(title = { Text("Chat") })
                }
            }
        }
        compose.onNodeWithTag(COMPANION_HEADER).assertContentDescriptionEquals("Sprout, 1 thing needs you").performClick()
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(1_000)
        assertEquals(1, opened)
        header = null
        compose.waitForIdle()
        compose.onNodeWithTag(COMPANION_HEADER).assertDoesNotExist()
    }

    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    @Test fun aChatsBarPutsTheCompanionBetweenBackAndTheTitleAndLeavesNoGapWithoutOne() {
        val title = "Investigate transcript memory growth across every paired machine"
        var header by mutableStateOf<CompanionDockState?>(state(0) {})
        compose.setContent {
            VerdeTheme {
                CompositionLocalProvider(LocalCompanionHeader provides header) {
                    androidx.compose.foundation.layout.Box(Modifier.requiredWidth(320.dp)) {
                        VerdeTopBar(title = { Text(title, Modifier.testTag("title"), maxLines = 1, overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis) },
                            showWorkspaceMenu = false, chat = true,
                            navigationIcon = { androidx.compose.material3.IconButton({}, Modifier.testTag("back")) {} },
                            actions = { androidx.compose.material3.TextButton({}, Modifier.testTag("agents")) { Text("Agents") } })
                    }
                }
            }
        }
        fun bounds(tag: String) = compose.onNodeWithTag(tag).getUnclippedBoundsInRoot()
        val icon = bounds(COMPANION_HEADER)
        assertEquals("right after Back's 48dp", 48f, icon.left.value, .5f)
        assertEquals(48f, icon.right.value - icon.left.value, .5f)
        assertEquals(CHAT_HEADER_HEIGHT.value / 2, (icon.top.value + icon.bottom.value) / 2, .5f)
        assertEquals(icon.right.value + 4, bounds("title").left.value, .5f)
        org.junit.Assert.assertTrue(bounds("agents").left >= bounds("title").right)
        org.junit.Assert.assertTrue("the title keeps a readable width", bounds("title").right - bounds("title").left >= 100.dp)

        header = null
        compose.waitForIdle()
        compose.onNodeWithTag(COMPANION_HEADER).assertDoesNotExist()
        assertEquals("only the title's own padding", 48f + 8, bounds("title").left.value, .5f)
    }

    @Test fun accessibleValueChangesWithTheCompanionsActualState() {
        var shown by mutableStateOf(state(0) {})
        compose.setContent { VerdeTheme { CompanionHeaderButton(shown) } }
        fun value(text: String) {
            compose.onNodeWithTag(COMPANION_HEADER).assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, text))
            compose.onAllNodes(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, text), useUnmergedTree = true).assertCountEquals(1)
        }
        value("Ready")
        shown = state(0, running = true) {}; compose.waitForIdle(); value("Working")
        shown = state(0, failed = 1) {}; compose.waitForIdle(); value("Failed")
        shown = state(1) {}; compose.waitForIdle(); value("Needs you")
        assertEquals("Listening", bubbleStateValue(CompanionState.Idle, 0, false, 0, TalkState.Listening()))
        assertEquals("Transcribing", bubbleStateValue(CompanionState.Idle, 0, false, 0, TalkState.Finishing("")))
        assertEquals("Live voice", bubbleStateValue(CompanionState.Idle, 0, false, 0, live = true))
    }

    @Test fun idleStatusSlotCreatesNoGhostNode() {
        compose.setContent {
            androidx.compose.foundation.layout.Row { StateMark(ChatState.Idle); Text("Chat") }
        }
        compose.onNodeWithText("Chat").assertExists()
        compose.onNodeWithContentDescription("Idle").assertDoesNotExist()
        assertEquals(1, compose.onRoot().fetchSemanticsNode().children.size)
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun sidebarAndRailDockHaveOneNamedKeyboardTargetWithTheActualState() {
        var rail by mutableStateOf(false)
        var opened = 0
        var shown by mutableStateOf(state(0) { opened++ })
        compose.setContent {
            VerdeTheme {
                androidx.compose.foundation.layout.Column(Modifier.requiredWidth(300.dp)) {
                    androidx.compose.material3.Button({}, Modifier.testTag("before")) { Text("Before") }
                    if (rail) CompanionRailDock(shown) else CompanionDock(shown)
                    androidx.compose.material3.Button({}, Modifier.testTag("after")) { Text("After") }
                }
            }
        }
        for (collapsed in listOf(false, true)) {
            rail = collapsed
            for ((current, value) in listOf(state(0) { opened++ } to "Ready",
                state(0, running = true) { opened++ } to "Working",
                state(0, failed = 1) { opened++ } to "Failed", state(1) { opened++ } to "Needs you")) {
                shown = current
                compose.waitForIdle()
                val description = bubbleDescription(current.name, current.count, current.failed)
                compose.onAllNodesWithContentDescription(description, useUnmergedTree = true).assertCountEquals(1)
                compose.onAllNodesWithText("Sprout").assertCountEquals(0)
                compose.onAllNodes(hasClickAction(), useUnmergedTree = true).assertCountEquals(3)
                val target = compose.onNodeWithContentDescription(description)
                target.assertHasClickAction().assert(SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Button))
                    .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription, value))
                compose.onNodeWithTag("before").performSemanticsAction(SemanticsActions.RequestFocus) { it() }
                compose.onRoot().performKeyInput { pressKey(Key.Tab) }
                target.assertIsFocused()
                compose.onRoot().performKeyInput { pressKey(Key.Enter) }
                compose.onRoot().performKeyInput { pressKey(Key.Tab) }
                compose.onNodeWithTag("after").assertIsFocused()
            }
        }
        assertEquals(8, opened)
    }

    @Test
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun largestCoverHeaderStatusWrapsInsteadOfTruncatingBesideActions() {
        compose.setContent {
            VerdeTheme {
                val density = androidx.compose.ui.platform.LocalDensity.current
                CompositionLocalProvider(androidx.compose.ui.platform.LocalDensity provides androidx.compose.ui.unit.Density(density.density, 2f)) {
                    androidx.compose.foundation.layout.Box(androidx.compose.ui.Modifier.requiredWidth(360.dp)) {
                        CompanionHeader(dev.verdeai.core.CompanionEntry("sprout", "Sprout"), null, CompanionState.Idle,
                            "1 chat failed", true, {}, {}, {}, {}, onLive = {}, onScheduled = {})
                    }
                }
            }
        }
        val layouts = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
        compose.onNodeWithText("1 chat failed").performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(layouts) }
        org.junit.Assert.assertFalse(layouts.single().hasVisualOverflow)
        org.junit.Assert.assertFalse(layouts.single().isLineEllipsized(layouts.single().lineCount - 1))
    }

    @Test
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun selectedCoverDrawerTitleWrapsAndUnreadUsesWeightWithNoStateMark() {
        val title = "Investigate transcript memory growth"
        compose.setContent {
            VerdeTheme {
                androidx.compose.foundation.layout.Column(androidx.compose.ui.Modifier.requiredWidth(315.dp)) {
                    DrawerChat(dev.verdeai.core.ThreadSummary("w", "t", title, "cursor", null, null,
                        open = true, archived = false, last_activity_at_ms = null, status = "idle", history_bucket = "today", state = "unread"),
                        active = true, canEdit = false, onAction = { _, _ -> }) {}
                    StateMark(ChatState.Unread)
                }
            }
        }
        val layouts = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
        compose.onNodeWithText(title, useUnmergedTree = true).performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(2, layouts.single().lineCount)
        assertEquals(androidx.compose.ui.text.font.FontWeight.SemiBold, layouts.single().layoutInput.style.fontWeight)
        compose.onNodeWithContentDescription("Unread").assertDoesNotExist()
    }
}
