package dev.verdeai.app

import android.graphics.Bitmap
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.*
import androidx.compose.material3.Surface
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ChatApproval
import dev.verdeai.core.ChatApprovalRequest
import dev.verdeai.core.ChatApprovalRequestRest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import java.io.File
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * Approval card "Allow the rest of this turn" and persistent "Not asking · Ask again" bar:
 * rendering, TalkBack semantics, immediate activation, and reviewer screenshots.
 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], qualifiers = "w411dp-h640dp-night-420dpi")
class NotAskingCardUiTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private val restOffer = ChatApprovalRequestRest(
        label = "Allow the rest of this turn",
        text = "Claude may change files and run commands in this workspace without asking. Verde still asks when it recognises deleting, publishing or anything outside. It can't see what a script does.",
        offer = "offer-token-1",
    )

    private fun approval(withRest: Boolean) = ChatApproval(
        turn_id = "turn-1",
        call_id = "call-1",
        title = "Claude wants to run a command",
        body = "npm test",
        request = ChatApprovalRequest(
            kind = "command",
            text = "npm test",
            exact = true,
            whole = true,
            speaker = "Claude",
            rest = if (withRest) restOffer else null,
        ),
    )

    @Test fun cardWithOfferShowsExplanationNonGreenButtonAndScreenshot() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ApprovalController(scope, "ws", "th", MutableStateFlow(null), host = { null })
        compose.setContent {
            VerdeTheme {
                Surface(Modifier.width(411.dp).padding(16.dp), color = VerdeColors.Background, contentColor = VerdeColors.Text) {
                    ApprovalCard(approval(withRest = true), controller)
                }
            }
        }
        compose.onNodeWithText("Allow the rest of this turn: Claude may change files", substring = true).assertIsDisplayed()
        compose.onNodeWithTag(APPROVAL_ALLOW_REST)
            .assertIsDisplayed()
            .assertContentDescriptionEquals("Allow the rest of this turn")
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Button))

        val view = compose.activity.window.decorView
        val image = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        compose.runOnUiThread { view.draw(android.graphics.Canvas(image)) }
        val file = File("build/reports/turnbutton/android-card.png").apply { parentFile!!.mkdirs() }
        file.outputStream().use { assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }
    }

    @Test fun cardWithoutOfferOmitsAllowRestButton() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ApprovalController(scope, "ws", "th", MutableStateFlow(null), host = { null })
        compose.setContent {
            VerdeTheme {
                Surface(Modifier.width(411.dp).padding(16.dp), color = VerdeColors.Background, contentColor = VerdeColors.Text) {
                    ApprovalCard(approval(withRest = false), controller)
                }
            }
        }
        compose.onNodeWithTag(APPROVAL_ALLOW_REST).assertDoesNotExist()
        compose.onNodeWithText("Allow the rest of this turn", substring = true).assertDoesNotExist()
    }

    @Test fun notAskingBarCallsAskAgainImmediatelyAndScreenshot() {
        var clicks = 0
        compose.setContent {
            VerdeTheme {
                Surface(Modifier.width(411.dp).padding(vertical = 16.dp), color = VerdeColors.Background, contentColor = VerdeColors.Text) {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        NotAskingBar { clicks++ }
                    }
                }
            }
        }
        compose.onNodeWithTag(NOT_ASKING_BAR).assertIsDisplayed()
        compose.onNodeWithText("Not asking \u00b7").assertIsDisplayed()
        compose.onNodeWithTag(NOT_ASKING_BUTTON)
            .assertIsDisplayed()
            .assertContentDescriptionEquals("Ask again")
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Button))
            .performClick()
        assertEquals(1, clicks)

        val view = compose.activity.window.decorView
        val image = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        compose.runOnUiThread { view.draw(android.graphics.Canvas(image)) }
        val file = File("build/reports/turnbutton/android-not-asking.png").apply { parentFile!!.mkdirs() }
        file.outputStream().use { assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }
    }

    @Test fun allowRestIgnoresEarlyTapsFromButtonAppearanceAndKeepsDenyApproveAnchored() {
        var hostChecks = 0
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val controller = ApprovalController(scope, "ws", "th", MutableStateFlow(null), host = { hostChecks++; null })
        var current by mutableStateOf(approval(withRest = false))

        compose.setContent {
            VerdeTheme {
                Box(Modifier.fillMaxSize().padding(16.dp), contentAlignment = Alignment.BottomCenter) {
                    ApprovalCard(current, controller)
                }
            }
        }
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        compose.mainClock.advanceTimeBy(1500L)
        shadowOf(Looper.getMainLooper()).idle()

        val denyBefore = compose.onNodeWithContentDescription(DENY_LABEL).fetchSemanticsNode().boundsInRoot
        val approveBefore = compose.onNodeWithContentDescription(APPROVE_LABEL).fetchSemanticsNode().boundsInRoot

        // Offer arrives after the card has already been on screen for 1.5 s.
        compose.runOnUiThread { current = approval(withRest = true) }
        shadowOf(Looper.getMainLooper()).idle()
        compose.mainClock.advanceTimeBy(50L)
        shadowOf(Looper.getMainLooper()).idle()

        // Deny and Approve remain in place in the bottom-anchored container.
        val denyAfter = compose.onNodeWithContentDescription(DENY_LABEL).fetchSemanticsNode().boundsInRoot
        val approveAfter = compose.onNodeWithContentDescription(APPROVE_LABEL).fetchSemanticsNode().boundsInRoot
        assertEquals(denyBefore.top, denyAfter.top, 0.5f)
        assertEquals(denyBefore.bottom, denyAfter.bottom, 0.5f)
        assertEquals(approveBefore.top, approveAfter.top, 0.5f)
        assertEquals(approveBefore.bottom, approveAfter.bottom, 0.5f)

        // Tap at 50 ms and at 650 ms after the button appears are ignored.
        compose.onNodeWithTag(APPROVAL_ALLOW_REST).assertIsDisplayed().performClick()
        assertEquals(0, hostChecks)
        compose.mainClock.advanceTimeBy(600L)
        shadowOf(Looper.getMainLooper()).idle()
        compose.onNodeWithTag(APPROVAL_ALLOW_REST).performClick()
        assertEquals(0, hostChecks)

        // Once 700 ms have elapsed since the button appeared, a tap reaches the controller.
        compose.mainClock.advanceTimeBy(100L)
        shadowOf(Looper.getMainLooper()).idle()
        compose.onNodeWithTag(APPROVAL_ALLOW_REST).performClick()
        assertEquals(1, hostChecks)
    }
}
