package dev.verdeai.app

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.width
import dev.verdeai.core.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * S31: the composer chip spec, locked. Every chip keeps its glyph and short label at large, XXL
 * and AX-L text, idle and while steering, in Claude and Codex chats: the chips wrap to more rows,
 * they never drop labels or run past the row, and the order is model · effort · speed · access.
 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w411dp-h891dp")
class ComposerChipsLayoutTest {
    @get:Rule val compose = createComposeRule()

    private fun catalogs(codex: Boolean) = ChatCatalogs(
        models = listOf(ChatChoice("", "Default"), ChatChoice("m", if (codex) "GPT-6.1 Sol" else "Opus 5.5")),
        efforts = listOf(ChatChoice("", "Default"), ChatChoice("low", "Low"), ChatChoice("high", "High")),
        access = listOf(ChatChoice("supervised", "Supervised"), ChatChoice("full_access", "Full access")),
        speeds = if (codex) listOf(ChatChoice("off", "Normal"), ChatChoice("on", "Fast")) else emptyList(),
        default_model_label = if (codex) "GPT-6.1 Sol" else "Opus 5.5")

    private fun state(steer: Boolean) = TranscriptState("w", "t", thread = ChatThreadView(
        thread = ThreadSummary("w", "t", "Chat", "codex", null, null, open = true, archived = false, last_activity_at_ms = null,
            status = if (steer) "working" else "idle", history_bucket = "today"),
        rows = listOf(ChatRow(id = "1", role = "user", body = "hello")),
        page = ChatPage(has_older = false, cursor = null, loading = false),
        turn = if (steer) ChatTurn("turn", "running") else null, approval = null, usage = null, stale = false, error = null))

    private fun view(codex: Boolean) = ChatComposerView(ChatDraft("1", if (codex) "steer this" else "", emptyList(), true),
        ChatSelection(provider = if (codex) "codex" else "claude"), catalogs(codex), emptyList(), provider_ready = true,
        can_send = true, can_stop = true, send_operation = null, followup = null, shell_confirmation = null, error = null)

    private data class Case(val fontScale: Float, val codex: Boolean, val steer: Boolean, val width: Int = 379, val autoModel: Boolean = false)

    private fun checkAll(cases: List<Case>) {
        var current by mutableStateOf(cases.first())
        compose.setContent {
            val base = LocalDensity.current
            val c = current
            CompositionLocalProvider(LocalDensity provides Density(base.density, c.fontScale)) {
                VerdeTheme {
                    Box(Modifier.requiredWidth(c.width.dp)) {
                        SettingsControls(
                            view(c.codex).let { if (c.autoModel) it.copy(catalogs = it.catalogs.copy(default_model_label = "Auto")) else it },
                            state(c.steer),
                            if (c.codex) "codex" else "claude",
                        ) {}
                    }
                }
            }
        }
        for (c in cases) {
            current = c
            compose.waitForIdle()
            val labels = if (c.codex) listOf(if (c.autoModel) "Auto" else "GPT-6.1 Sol", "Auto", "Std", "Full").distinct() else listOf("Opus 5.5", "Auto", "Full")
            val row = compose.onNodeWithTag(COMPOSER_CHIPS).getUnclippedBoundsInRoot()
            val lefts = labels.map { label ->
                val node = compose.onAllNodes(hasText(label), useUnmergedTree = true).onFirst()
                node.assertExists("$label at ${c.fontScale}x (codex=${c.codex}, steer=${c.steer})")
                val bounds = node.getUnclippedBoundsInRoot()
                assertTrue("$label stays inside the row at ${c.fontScale}x", bounds.right <= row.right + 1.dp && bounds.left >= row.left - 1.dp)
                bounds
            }
            if (c.autoModel) {
                // Model and effort both say Auto; finding just one could hide a squeezed model label.
                compose.onAllNodes(hasText("Auto"), useUnmergedTree = true).assertCountEquals(2)
                compose.onAllNodes(hasText("Auto"), useUnmergedTree = true).fetchSemanticsNodes().indices.forEach { index ->
                    val layouts = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
                    compose.onAllNodes(hasText("Auto"), useUnmergedTree = true)[index]
                        .performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(layouts) }
                    val layout = layouts.single()
                    assertTrue("Auto must fit its actual slot at ${c.width} dp/${c.fontScale}",
                        layout.multiParagraph.intrinsics.maxIntrinsicWidth <= layout.layoutInput.constraints.maxWidth)
                    assertFalse(layout.isLineEllipsized(0))
                }
            }
            // Reading order: model · effort · speed · access (rows wrap, but never reorder).
            lefts.zipWithNext().forEach { (a, b) -> assertTrue("order at ${c.fontScale}x", b.top > a.top + 1.dp || b.left > a.left) }
            // Every chip keeps its name on its own node.
            listOf("Model", "Effort", "Access").forEach { compose.onNodeWithContentDescription("$it:", substring = true).assertExists() }
            if (c.codex) compose.onNodeWithContentDescription("Speed: Standard. Change").assertExists()
        }
    }

    @Test
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    @Config(sdk = [35], qualifiers = "w360dp-h900dp-420dpi")
    fun coverAutoModelAndSteerKeepWholeShortLabels() = checkAll(listOf(
        Case(1f, codex = true, steer = false, width = 328, autoModel = true),
        Case(2f, codex = true, steer = true, width = 328, autoModel = true),
    ))

    @Test fun phoneScaleAndProviderMatrixKeepsLabelsAndOrder() = checkAll(listOf(
        Case(1.0f, codex = true, steer = false),
        Case(1.3f, codex = false, steer = false),
        Case(1.3f, codex = true, steer = true),
        Case(1.8f, codex = true, steer = false),
        Case(1.8f, codex = false, steer = true),
        Case(2.0f, codex = false, steer = false),
        Case(2.0f, codex = true, steer = true),
    ))

    @Test
    @OptIn(ExperimentalTestApi::class)
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    @Config(sdk = [35], qualifiers = "w411dp-h900dp-420dpi")
    fun phoneAndCoverIncludeAttachAndSendBeforeDecidingToWrap() {
        var width by mutableStateOf(411)
        var scale by mutableStateOf(1f)
        var codex by mutableStateOf(true)
        var steer by mutableStateOf(false)
        compose.setContent {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, scale)) {
                VerdeTheme {
                    // The phone card has 8dp outer +12dp inner padding on each side. Send owns
                    // another 48dp plus its 4dp gap. Typed Steer also keeps Stop beside Send.
                    Row(Modifier.requiredWidth((width - 40).dp), verticalAlignment = Alignment.Bottom,
                        horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        Box(Modifier.weight(1f)) {
                            SettingsControls(view(codex), state(steer), if (codex) "codex" else "claude",
                                leading = { Box(Modifier.size(48.dp).testTag("attach")) }) {}
                        }
                        if (steer && codex) Box(Modifier.size(48.dp).testTag("stop"))
                        Box(Modifier.size(48.dp).testTag("send"))
                    }
                }
            }
        }
        for (w in listOf(411, 360)) for (s in listOf(1f, 1.3f, 2f))
            for (provider in listOf(true, false)) for (working in listOf(false, true)) {
                width = w; scale = s; codex = provider; steer = working; compose.waitForIdle()
                val attach = compose.onNodeWithTag("attach").getUnclippedBoundsInRoot()
                val send = compose.onNodeWithTag("send").getUnclippedBoundsInRoot()
                val actionsLeft = if (working && provider) compose.onNodeWithTag("stop").getUnclippedBoundsInRoot().left else send.left
                val kinds = if (provider) listOf("Model", "Effort", "Speed", "Access") else listOf("Model", "Effort", "Access")
                for (kind in kinds) {
                    val node = compose.onNodeWithContentDescription("$kind:", substring = true)
                    val bounds = node.getUnclippedBoundsInRoot()
                    node.assertTouchHeightIsEqualTo(48.dp).assertTouchWidthIsEqualTo(maxOf(48.dp, bounds.width))
                    assertTrue("$kind stays before actions at $w/$s", bounds.right <= actionsLeft && bounds.left >= attach.left)
                    // At 360dp, seven 48dp targets (Attach, four chips, Stop, Send) need two rows.
                    if (s == 1f && (w == 411 || !provider || !working)) assertTrue("One row at $w/$s, codex=$provider, steer=$working: $bounds",
                        kotlin.math.abs((bounds.top + bounds.bottom - send.top - send.bottom).value) < 1f)
                }
                val model = compose.onNode(hasText(if (provider) "GPT" else "Opu", substring = true), useUnmergedTree = true)
                val layouts = mutableListOf<androidx.compose.ui.text.TextLayoutResult>()
                model.performSemanticsAction(androidx.compose.ui.semantics.SemanticsActions.GetTextLayoutResult) { it(layouts) }
                val text = layouts.single().layoutInput.text.text
                assertTrue("Readable model at $w/$s: $text", if (provider) text.startsWith("GPT") && text.endsWith("Sol")
                    else text.startsWith("Opu") && text.endsWith("5.5"))
                val layout = layouts.single()
                // Native paragraph widths can exceed an integer text box by a float rounding
                // fraction at1.3x. Check the painted line and available slot with a 1px tolerance.
                assertEquals(1, layout.lineCount)
                assertFalse(layout.isLineEllipsized(0))
                assertTrue("Model stays in its slot at $w/$s: $text",
                    layout.getLineRight(0) <= layout.size.width + 1f &&
                        layout.multiParagraph.intrinsics.maxIntrinsicWidth <= layout.layoutInput.constraints.maxWidth + 1f)
            }
    }
}
