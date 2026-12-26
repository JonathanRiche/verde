package dev.verdeai.app

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Surface
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ThreadSummary
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The branching mark on chat rows follows the core's `orchestrating_label` and nothing else. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h500dp-420dpi")
class OrchestratingMarkTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private val label = "Orchestrating: 2 chats working"
    private fun row(id: String, title: String, state: ChatState, pinned: Boolean = false, orchestrating: String = "") =
        ListRow("h", "Lightning", "w", id, title, "claude", if (state == ChatState.Running) "working" else "idle", state,
            0, "verde", pinned = pinned, orchestrating = orchestrating)
    private fun thread(orchestrating: String) = ThreadSummary("w", "t", "Ship the release", "claude", null, null,
        open = true, archived = false, last_activity_at_ms = null, status = "idle", history_bucket = "today", state = "idle",
        orchestrating_label = orchestrating)

    @Test
    fun listRowShowsTheMarkBesideThePinWhileChildrenWorkAndDropsItAfter() {
        var words by mutableStateOf(label)
        compose.setContent { VerdeTheme {
            ListChatRow(row("t", "Ship the release", ChatState.Idle, pinned = true, orchestrating = words), 0, false, false, 0, false) {}
        } }
        compose.onNodeWithTag(ORCHESTRATING_MARK, useUnmergedTree = true).assertExists()
        compose.onNodeWithTag("pin-indicator-h/w/t", useUnmergedTree = true).assertExists()
        compose.onNodeWithContentDescription(label, substring = true).assertExists()
        words = ""
        compose.waitForIdle()
        compose.onNodeWithTag(ORCHESTRATING_MARK, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithTag("pin-indicator-h/w/t", useUnmergedTree = true).assertExists()
        compose.onNodeWithContentDescription("Orchestrating", substring = true).assertDoesNotExist()
    }

    @Test
    fun drawerRowFollowsTheLabelWithAnIdleParent() {
        var words by mutableStateOf(label)
        compose.setContent { VerdeTheme { DrawerChat(thread(words), active = false, canEdit = false, onAction = { _, _ -> }) {} } }
        compose.onNodeWithTag(ORCHESTRATING_MARK, useUnmergedTree = true).assertExists()
        compose.onNodeWithContentDescription(label, substring = true).assertExists()
        words = ""
        compose.waitForIdle()
        compose.onNodeWithTag(ORCHESTRATING_MARK, useUnmergedTree = true).assertDoesNotExist()
    }

    @Test
    fun onlyRowsWithWorkingChildrenShowTheMark() {
        compose.setContent { VerdeTheme {
            Surface(Modifier.width(411.dp), color = VerdeColors.Panel, contentColor = VerdeColors.Text) { Column {
                ListChatRow(row("a", "Ship the release", ChatState.Idle, orchestrating = label), 0, true, false, 0, false) {}
                ListChatRow(row("b", "Rework the billing importer and its very long migration plan", ChatState.Running, pinned = true, orchestrating = label), 0, true, false, 0, false) {}
                ListChatRow(row("c", "Choose a database", ChatState.NeedsYou, orchestrating = label), 0, true, false, 0, true) {}
                ListChatRow(row("d", "Pinned, nothing running", ChatState.Idle, pinned = true), 0, true, false, 0, false) {}
                ListChatRow(row("e", "Plain chat", ChatState.Unread), 0, true, false, 0, false) {}
            } }
        } }
        compose.onAllNodesWithTag(ORCHESTRATING_MARK, useUnmergedTree = true).assertCountEquals(3)
    }
}
