package dev.verdeai.app

import android.graphics.Bitmap
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.*
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*
import java.io.File
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** The agents capsule is a compact centred pill that opens the agents list and dismisses itself. */
@RunWith(RobolectricTestRunner::class)
class AgentCapsuleRenderTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @After fun clearDismissals() = AgentDismissals.signatures.clear()

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    @Config(sdk = [35], qualifiers = "w411dp-h200dp-420dpi")
    fun capsuleIsCentredCompactAndDismissable() {
        val agents = ChatOrchestration(
            links = listOf(
                ChatLinkedAgent("a", title = "Clean up uncommitted work", provider = "claude", status = "running"),
                ChatLinkedAgent("b", title = "Mobile answered rows", provider = "codex", status = "running"),
                ChatLinkedAgent("c", title = "Explore icons", provider = "antigravity", status = "running"),
                ChatLinkedAgent("d", title = "Fourth helper", provider = "claude", status = "running"),
            ),
            waiting_count = 4, working_count = 4)
        var opened = 0
        compose.setContent {
            VerdeTheme {
                Box(Modifier.fillMaxWidth().background(VerdeColors.Background).padding(vertical = 24.dp)) {
                    AgentsWaitingBar(agents) { opened++ }
                }
            }
        }
        compose.onNodeWithTag(AGENTS_BAR_TITLE, useUnmergedTree = true).assertTextEquals("4 working")
        compose.onNodeWithText("+1", useUnmergedTree = true).assertExists()
        val root = compose.onRoot().getUnclippedBoundsInRoot()
        val title = compose.onNodeWithTag(AGENTS_BAR_TITLE, useUnmergedTree = true).getUnclippedBoundsInRoot()
        val dismiss = compose.onNodeWithTag(AGENTS_BAR_ACTION, useUnmergedTree = true).getUnclippedBoundsInRoot()
        // Compact and centred: well inside both edges, not a full-width strip.
        assertTrue(dismiss.right < root.right - 60.dp)
        assertTrue(title.left > root.left + 60.dp)

        // Kept in the build tree so a reviewer can look at the rendered capsule.
        val view = compose.activity.window.decorView
        val shot = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        compose.runOnUiThread { view.draw(android.graphics.Canvas(shot)) }
        File("build/reports/agents-capsule").apply { mkdirs() }.resolve("android-capsule.png")
            .outputStream().use { shot.compress(Bitmap.CompressFormat.PNG, 100, it) }

        compose.onNodeWithContentDescription("4 agents working. Show agents").performClick()
        assertEquals(1, opened)
        compose.onNodeWithContentDescription("Dismiss agents").performClick()
        compose.onNodeWithTag(AGENTS_BAR_TITLE, useUnmergedTree = true).assertDoesNotExist()
    }
}
