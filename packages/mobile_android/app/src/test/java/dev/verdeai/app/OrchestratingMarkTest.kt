package dev.verdeai.app

import android.graphics.Bitmap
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
import java.io.File
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** The branching mark on chat rows follows the core's `orchestrating_label` and nothing else. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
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

    @Test @Config(sdk = [35], qualifiers = "w411dp-h500dp-night-420dpi")
    fun rowsRenderInDark() = render("dark")

    @Test @Config(sdk = [35], qualifiers = "w411dp-h500dp-notnight-420dpi")
    fun rowsRenderInLight() = render("light")

    /** Kept in the build tree so a reviewer can look at the rows; fake chats only. */
    private fun render(name: String) {
        compose.setContent { VerdeTheme {
            Surface(Modifier.width(411.dp), color = VerdeColors.Panel, contentColor = VerdeColors.Text) { Column {
                ListChatRow(row("a", "Ship the release", ChatState.Idle, orchestrating = label), 0, true, false, 0, false) {}
                ListChatRow(row("b", "Rework the billing importer and its very long migration plan", ChatState.Running, pinned = true, orchestrating = label), 0, true, false, 0, false) {}
                ListChatRow(row("c", "Choose a database", ChatState.NeedsYou, orchestrating = label), 0, true, false, 0, true) {}
                ListChatRow(row("d", "Pinned, nothing running", ChatState.Idle, pinned = true), 0, true, false, 0, false) {}
                ListChatRow(row("e", "Plain chat", ChatState.Unread), 0, true, false, 0, false) {}
            } }
        } }
        val marks = compose.onAllNodesWithTag(ORCHESTRATING_MARK, useUnmergedTree = true)
        marks.assertCountEquals(3)
        val view = compose.activity.window.decorView
        val image = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        compose.runOnUiThread { view.draw(android.graphics.Canvas(image)) }
        val file = File("build/reports/orchestrating-mark/android-$name.png").apply { parentFile!!.mkdirs() }
        file.outputStream().use { assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }
    }
}
